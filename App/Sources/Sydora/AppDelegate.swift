import AppKit
import SydoraRuntime
import SydoraCore
import SydoraLocalization
import SydoraShared
import SwiftUI
import WebKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let selfTest: Bool
    private(set) var library: Library!
    private(set) var history: History!
    /// All browser windows, the first one opened at launch.
    private(set) var browsers: [BrowserWindowController] = [] {
        // Sydora: live folders refresh only the spaces shown in a window.
        didSet { LiveFolders.shared.visibilityChanged() }
    }
    private weak var lastActiveBrowser: BrowserWindowController?
    /// The blank page that tells Chrome to quit when no other page is open.
    private var quitHelperPage: OACPane?
    /// Quitting has started: Chrome is closing.
    private var isQuitting = false
    private var quitStarted: Date?
    /// macOS's memory-pressure notifications (watchMemoryPressure).
    private var memoryPressure: DispatchSourceMemoryPressure?

    /// The window menu commands act on: the one used last.
    var browser: BrowserWindowController? {
        lastActiveBrowser ?? browsers.first
    }

    /// The last normal window: links from other apps, Little Sydora and
    /// tabs Chrome opens by itself go there, never into a private or
    /// separate window.
    var mainBrowser: BrowserWindowController? {
        if let last = lastActiveBrowser, !last.isStandalone { return last }
        return browsers.first { !$0.isStandalone }
    }
    private(set) var settingsWindow: NSWindow?
    private var pendingURLs: [String] = []
    private var test: SelfTest?
    /// Sydora: when the launch finished restoring the session; until a
    /// short grace after it, external tabs may be a restored Chromium
    /// session (ExternalOpenPolicy).
    private var sessionRestoredAt: Date?

    init(selfTest: Bool) {
        self.selfTest = selfTest
    }

    /// When macOS runs short of memory, background tabs go to sleep early
    /// instead of after Settings' delay: on a warning those idle for 15
    /// minutes (only if sleeping tabs is on), on critical pressure every
    /// background tab idle for a minute. Sleeping keeps a tab's place,
    /// address and title; it loads again when shown (sleepInactiveTabs).
    private func watchMemoryPressure() {
        // Sydora: the resource governor also hears when pressure ends.
        let governed = ResourceGovernor.shared.isEnabled
        let source = DispatchSource.makeMemoryPressureSource(eventMask: governed ? [.normal, .warning, .critical] : [.warning, .critical],
                                                             queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data else { return }
            MainActor.assumeIsolated { self?.memoryPressureEvent(event, governed: governed) }
        }
        source.resume()
        memoryPressure = source
    }

    /// One memory-pressure event from macOS, for everything that listens
    /// (the single source of the performance constitution's rule 9).
    func memoryPressureEvent(_ event: DispatchSource.MemoryPressureEvent, governed: Bool) {
        guard !isQuitting else { return }
        let critical = event.contains(.critical)
        // Sydora: integrations stop background work under pressure. Only on
        // warning or critical: LiveFolders takes every call as pressure and
        // lets it decay by itself.
        if critical || event.contains(.warning) { LiveFolders.shared.memoryPressure(critical: critical) }
        if governed {
            ResourceGovernor.shared.systemPressure(critical ? .critical : event.contains(.warning) ? .warning : .normal)
            return
        }
        let setting = library?.settings.sleepAfterMinutes ?? 0
        guard critical || setting > 0 else { return }
        let minutes = critical ? 1 : min(15, setting)
        log("memory pressure (\(critical ? "critical" : "warning")): sleeping tabs idle for \(minutes) min")
        for browser in browsers { browser.sleepInactiveTabs(olderThan: minutes) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The self-test runs in the background: no Dock icon, no focus.
        NSApp.setActivationPolicy(selfTest ? .accessory : .regular)
        ShortcutMonitor.install(target: self)
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                               queue: .main) { [weak self] note in
            guard let number = (note.object as? NSWindow)?.windowNumber else { return }
            MainActor.assumeIsolated {
                if let window = NSApp.window(withWindowNumber: number) { self?.windowBecameKey(window) }
            }
        }
        log("Chromium \(OACEngine.versionString)")
        if !selfTest {
            // The crashes since the last launch, before this one can add any.
            CrashReports.shared.collectAtLaunch()
            CrashReports.shared.installSignalHandlers()
            startFeatureSwitches()
            watchMemoryPressure()
        } else if CommandLine.arguments.contains("--resource-bench") {
            watchMemoryPressure()  // Sydora: the benchmark hears memory pressure as everyday use does
        }
        OACPane.renderProcessGoneHandler = { status, code in
            MainActor.assumeIsolated { CrashReports.shared.rendererGone(status: status, code: code) }
        }
        AppIcons.repairBundle()
        SpotifyPlayer.shared.start(readState: !selfTest)
        library = Library.load()
        // Sydora: the resource governor watches every window's tabs.
        ResourceGovernor.shared.browsers = { [weak self] in self?.browsers ?? [] }
        ResourceGovernor.shared.start()
        // A library from a backup may carry a language the preferences did
        // not know yet (for example on a fresh Mac). The next launch uses it.
        if UserDefaults.standard.string(forKey: Localization.selectionKey) == nil {
            Localization.setSelection(library.settings.language)
        }
        // With the user's own shortcuts (Settings › Tastatur).
        rebuildMenu()
        library.settings.applyToChromium()
        history = History()
        history.warmUp()
        // A second launch (another copy of the app, or `open` again) ends up
        // here: show the window and open any links it carried.
        OACEngine.relaunchHandler = { [weak self] arguments in
            MainActor.assumeIsolated {
                guard let self else { return }
                log("launched again with \(arguments)")
                for url in arguments where url.hasPrefix("http://") || url.hasPrefix("https://") {
                    self.openExternal(url)
                }
                self.mainBrowser?.showWindow(nil)
                if !self.selfTest { NSApp.activate() }
            }
        }
        OACEngine.whenReady { [self] in
            let browser = BrowserWindowController(library: library, history: history)
            browsers = [browser]
            BoostStore.shared.onChange = { [weak self] boost in
                for browser in self?.browsers ?? [] { browser.applyBoost(boost) }
            }
            // Sydora: tabs Chrome or an extension opens by themselves keep
            // their profile (ExternalOpenPolicy). Engines with the context
            // bridge say which profile opened them; older engines give the
            // address only, and the selector is missing there.
            OACPane.externalTabHandler = { [weak self] url in
                MainActor.assumeIsolated {
                    self?.openExternalTab(ExternalOpenRequest(url: url, source: .unknown))
                }
            }
            if AppDelegate.engineHasExternalTabContext {
                OACPane.externalTabContextHandler = { [weak self] url, profileDirectory, isPrivate in
                    MainActor.assumeIsolated {
                        let source: ExternalOpenRequest.Source = isPrivate ? .privateProfile : .profile(profileDirectory)
                        self?.openExternalTab(ExternalOpenRequest(url: url, source: source))
                    }
                }
            }
            // chrome://help: Sydora's own About window, with both versions.
            OACPane.aboutPageHandler = { [weak self] in
                MainActor.assumeIsolated { self?.showAbout(nil) }
            }
            LiveFolders.shared.visibleSpaceIDs = { [weak self] in
                Set(self?.browsers.filter { $0.window?.isVisible == true && $0.window?.isMiniaturized == false }
                    .map(\.state.space.id) ?? [])
            }
            LiveFolders.shared.start(library)
            if !selfTest { Sharing.shared.start(library) }
            MorningBrief.shared.start(library)
            ClaudeSessions.shared.start(library)
            Meetings.shared.onReminder = { [weak self] meeting in
                guard let self, let browser = self.mainBrowser else { return }
                browser.showToast(L("„%@“ beginnt gleich", meeting.title), symbol: "calendar")
                if !NSApp.isActive, !self.selfTest { NSApp.requestUserAttention(.informationalRequest) }
            }
            if !selfTest { Meetings.shared.start(enabled: library.settings.meetingBar) }
            // DevTools' own Dock side menu: the choice is kept like the menu's.
            OACPane.devToolsDockHandler = { [weak self] dock in
                MainActor.assumeIsolated {
                    guard let self, let choice = DevToolsDock.allCases.first(where: { $0.dock == dock }) else { return }
                    self.library.settings.devToolsDock = choice
                    self.library.setNeedsSave()
                }
            }
            OACPane.askAboutSelectionTitle = "Claude fragen"
            OACPane.downloadHandler = { [weak self] download in
                MainActor.assumeIsolated { Downloads.shared.update(download, in: self?.mainBrowser) }
            }
            ExtensionChanges.shared.start()
            // The first launch starts with the onboarding; the browser window
            // comes in behind it. --skip-onboarding leaves it out.
            let onboarding = !selfTest && library.settings.onboardingPending
                && !CommandLine.arguments.contains("--skip-onboarding")
            if !onboarding { browser.showWindow(nil) }
            if selfTest {
                test = SelfTest(browser: browser)
                test?.start()
            } else {
                browser.restoreSession()
                restoreSeparateWindows(from: browser)
                sessionRestoredAt = Date()
                // The main window stays in front of the windows that came back.
                if !onboarding { browser.window?.makeKeyAndOrderFront(nil) }
                for url in pendingURLs { openExternal(url) }
                pendingURLs = []
                if onboarding {
                    startOnboarding(mode: .firstRun)
                } else {
                    offerArcImportOnFirstRun()
                    // After the Arc import question, not on top of it.
                    after(1) { [weak self] in self?.offerDefaultBrowserOnce() }
                }
                importArcFaviconsOnce()
                Updater.shared.start()
                AppIcons.applyAtLaunch(spaceHex: browser.state.space.colorHex)
                if let result = ArcProfileImport.takeResult() {
                    let alert = NSAlert()
                    alert.messageText = L("Import aus Arc")
                    alert.informativeText = result
                    alert.runModal()
                }
                if let result = Backups.takeResult() {
                    let alert = NSAlert()
                    alert.messageText = L("Sicherung importiert")
                    alert.informativeText = result
                    alert.runModal()
                }
                Backups.shared.start(library: library)
                after(2) { [weak self] in
                    CrashReports.shared.offer { url in _ = self?.mainBrowser?.openInNewTab(url.absoluteString) }
                }
                if let result = CredentialImport.takeResult() {
                    let alert = NSAlert()
                    alert.messageText = L("Logins und Passwörter importiert")
                    alert.informativeText = result
                    alert.runModal()
                }
            }
        }
        if !selfTest {
            NSApp.activate()
        }
    }

    /// The remote feature switches at launch and every six hours; a feature
    /// switched off while it shows closes.
    private func startFeatureSwitches() {
        let build = Updater.shared.currentBuild
        let chromium = OACEngine.versionString
        let refresh: @Sendable () -> Void = { FeatureSwitches.shared.refresh(build: build, chromium: chromium) }
        refresh()
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in refresh() }
        NotificationCenter.default.addObserver(forName: FeatureSwitches.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.featureSwitchesChanged() }
        }
    }

    func featureSwitchesChanged() {
        let switches = FeatureSwitches.shared
        if !switches.disabled.isEmpty {
            log("features switched off: \(switches.disabled.keys.map(\.rawValue).sorted())")
        }
        for browser in browsers {
            if !switches.isOn(.peek) { browser.peek.close() }
            if !switches.isOn(.tabPreviews) { browser.tabPreview.hide() }
        }
    }

    /// The menu bar, again after a shortcut changed.
    func rebuildMenu() {
        NSApp.mainMenu = MainMenu.build(target: self)
    }

    /// ⌘Q goes through Sydora's shortcuts, so neither the page nor
    /// Chrome's own handling of the key can swallow it.
    @objc func quit(_ sender: Any?) {
        NSApp.terminate(sender)
    }

    /// Set by the self-test: a quit is noted instead of carried out.
    var quitProbe: (() -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        CaptureController.shared.releaseForTermination()
        if let quitProbe {
            quitProbe()
            return .terminateCancel
        }
        // Chrome, while it closes its windows, asks NSApp to terminate again
        // (its own path to the end): that must not start the quit once more,
        // or Chrome waits for the pages' "Leave site?" after all.
        if isQuitting {
            // ⌘Q again while Chrome has not closed: it never will on its own
            // (the DevTools "Browser.close" got lost), and every quit would be
            // cancelled from now on. Chrome's own orderly shutdown instead.
            if let quitStarted, Date().timeIntervalSince(quitStarted) > 3 { forceChromeShutdown() }
            return .terminateCancel
        }
        isQuitting = true
        quitStarted = Date()
        // The same if Chrome is still running after a while.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.forceChromeShutdown() }
        AgentSession.stopAll()
        // Separate windows are saved with the library (see
        // restoreSeparateWindows) and come back at the next launch.
        library?.freeze()
        history?.flush()
        if !selfTest {
            AppIcons.saveForDock()
            Updater.shared.installOnQuit()
        }
        releaseChromeForQuit()
        return .terminateNow
    }

    /// Chrome started without a window of its own and with a DevTools port
    /// (KI-Steuerung) takes itself for driven by an automation tool and keeps
    /// running until told so over DevTools ("Browser.close"), whatever else
    /// asks it to quit. A page's own DevTools connection tells it, then Chrome
    /// quits as usual (pages close without "Leave site?", as Sydora closes
    /// tabs anyway).
    /// SIGTERM to ourselves: Chrome's handler shuts the browser down in
    /// order (profiles, cookies and the library are written), as for ⌘Q.
    private func forceChromeShutdown() {
        guard isQuitting, !selfTest else { return }
        log("quit: Chrome did not close after Browser.close; SIGTERM")
        kill(getpid(), SIGTERM)
    }

    private func releaseChromeForQuit() {
        log("quitting")
        let loaded = browsers.lazy.flatMap(\.allTabs).compactMap { $0.pane as? OACPane }.first { $0.isLoaded }
        if let loaded {
            loaded.callDevToolsMethod("Browser.close", params: [:], completion: nil)
            return
        }
        // No page is open (every tab asleep): a blank one, only for this.
        let page = OACPane(profile: OACProfile.default, url: "about:blank")
        page.load()
        page.callDevToolsMethod("Browser.close", params: [:], completion: nil)
        quitHelperPage = page
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let onboarding {
            onboarding.window.makeKeyAndOrderFront(nil)
            return true
        }
        mainBrowser?.showWindow(nil)
        return true
    }

    // MARK: Windows

    /// ⌘N and ⌘⇧N: another window on the same spaces and tabs, or a private
    /// one. It opens with the command bar, like a new tab.
    @discardableResult
    func openWindow(isPrivate: Bool, showingCommandBar: Bool = true) -> BrowserWindowController {
        let browser = BrowserWindowController(library: library, history: history, isPrivate: isPrivate,
                                              cascadingFrom: self.browser?.window)
        browsers.append(browser)
        lastActiveBrowser = browser
        browser.showWindow(nil)
        browser.layoutContent()
        if showingCommandBar { browser.commandBar.show(mode: .newTab) }
        return browser
    }

    /// A window of its own for tabs dragged out of the sidebar, at |point|
    /// (under the mouse, fully on its screen). Smaller than the main window.
    func openSeparateWindow(home: Space, from source: BrowserWindowController, at point: NSPoint?,
                            frame savedFrame: NSRect? = nil) -> BrowserWindowController {
        let browser = BrowserWindowController(library: library, history: history, separateFrom: home,
                                              cascadingFrom: source.window)
        browsers.append(browser)
        if let window = browser.window, let savedFrame {
            window.setFrame(savedFrame, display: false)
        } else if let window = browser.window {
            var frame = window.frame
            frame.size = NSSize(width: min(frame.width, 1180), height: min(frame.height, 780))
            if let point {
                let screen = NSScreen.screens.first { $0.frame.contains(point) }?.visibleFrame ?? frame
                frame.origin.x = min(max(point.x - 160, screen.minX), screen.maxX - frame.width)
                frame.origin.y = min(max(point.y - frame.height + 20, screen.minY), screen.maxY - frame.height)
            }
            window.setFrame(frame, display: false)
        }
        if selfTest {
            // The background self-test never puts a window in front.
            browser.window?.orderBack(nil)
            browser.layoutContent()
        } else {
            browser.showWindow(nil)
        }
        return browser
    }

    /// The separate windows open at the last quit come back, each on the
    /// display it was on; from then on every save keeps the open ones.
    private func restoreSeparateWindows(from source: BrowserWindowController) {
        for saved in library.separateWindows where !saved.tabs.isEmpty {
            guard let home = library.space(id: saved.homeSpaceID) ?? library.spaces.first else { continue }
            let browser = openSeparateWindow(home: home, from: source, at: nil,
                                             frame: BrowserWindowController.restoredFrame(saved))
            browser.restoreSeparate(saved)
        }
        library.separateWindowsSnapshot = { [weak self] in
            self?.browsers.compactMap(\.separateWindowData) ?? []
        }
    }

    @objc func newWindow(_ sender: Any?) { openWindow(isPrivate: false) }
    @objc func newPrivateWindow(_ sender: Any?) { openWindow(isPrivate: true) }
    @objc func closeWindow(_ sender: Any?) { (NSApp.keyWindow?.parent ?? NSApp.mainWindow)?.performClose(nil) }

    func browserBecameActive(_ browser: BrowserWindowController) {
        lastActiveBrowser = browser
    }

    /// A window became key: the browser it belongs to (a tab's window sits
    /// on its browser window, and never becomes main itself) is the one ⌘W,
    /// ⌘T and the other commands act on.
    func windowBecameKey(_ window: NSWindow) {
        let owner = window.parent ?? window
        if let browser = browsers.first(where: { $0.window === owner }) {
            lastActiveBrowser = browser
        }
    }

    /// The last normal window only hides (its tabs keep running); private
    /// and separate windows and further normal windows close.
    func browserMayClose(_ browser: BrowserWindowController) -> Bool {
        browser.isStandalone || browsers.filter { !$0.isStandalone }.count > 1
    }

    func browserDidClose(_ browser: BrowserWindowController) {
        browsers.removeAll { $0 === browser }
        if lastActiveBrowser === browser { lastActiveBrowser = nil }
        if browser.isPrivate, !browsers.contains(where: \.isPrivate) {
            PrivacyShield.forgetPrivateBrowsing()
            library.settings.applyToChromium()
        }
    }

    /// Links opened from other apps (when Sydora is the default browser).
    func application(_ application: NSApplication, open urls: [URL]) {
        let strings = urls.map(\.absoluteString)
        guard browser != nil else {
            pendingURLs += strings
            return
        }
        for url in strings { openExternal(url) }
    }

    /// Sydora: whether the engine binary has the context bridge
    /// (OACPane.externalTabContextHandler). Engines built before it don't,
    /// and setting the property there would crash.
    static var engineHasExternalTabContext: Bool {
        (OACPane.self as AnyObject).responds(to: NSSelectorFromString("setExternalTabContextHandler:"))
    }

    /// Sydora: a tab Chrome or an extension opened by itself, placed by
    /// ExternalOpenPolicy (never in another profile's space).
    /// |restoring| overrides the launch window (self-test).
    func openExternalTab(_ request: ExternalOpenRequest, restoring: Bool? = nil) {
        guard let browser = mainBrowser else { return }
        let restoring = restoring ?? ExternalOpenPolicy.isRestoring(restoredAt: sessionRestoredAt)
        switch ExternalOpenPolicy.decide(request, library: library, current: browser.state.space, restoring: restoring) {
        case .select(let open):
            browser.select(open)
        case .open(let space) where space === browser.state.space:
            browser.openInNewTab(request.url, in: space)
        case .open(let space):
            // Its own profile's space, in the background: switching spaces
            // under the user because an extension opened a page would lose
            // their place.
            let tab = browser.openInNewTab(request.url, in: space, select: false)
            browser.showToast(L("In „%@“ geöffnet", space.name), symbol: "plus.square.on.square",
                              action: ToastAction(title: L("Zeigen")) { [weak browser, weak tab] in
                                  guard let browser, let tab, browser.library.item(id: tab.id) != nil else { return }
                                  browser.select(tab)
                              })
        case .refuse(.restoredElsewhere):
            // Already open in another space: neither a copy here (with this
            // space's profile) nor a guess at which space meant it.
            log("restored external tab already open in another space; not copied")
        case .refuse(.privateSource):
            // Never into the library: it would be saved and reopened with a
            // normal profile.
            log("external tab from a private profile not adopted")
        case .refuse(.noSpaceForProfile(let profile)):
            log("external tab from profile \(profile) not opened: no space uses it")
            browser.showToast(L("Eine Erweiterung wollte eine Seite in einem Profil öffnen, das kein Space verwendet."),
                              symbol: "exclamationmark.triangle", closable: true)
        }
    }

    /// A link from another app: a matching link rule decides the space,
    /// otherwise Little Sydora or the current space.
    func openExternal(_ url: String) {
        // A share link (https://shtrl.ink/s/#…, sydora://share#…) is added, not loaded.
        if let parsed = URL(string: url), let link = ShareURL(url: parsed) {
            ShareWindows.open(link, app: self)
            return
        }
        guard let browser = mainBrowser else { return }
        if library.settings.linksToOpenTab, let tab = openTab(showing: url, in: browser) {
            browser.showWindow(nil)
            browser.select(tab)
            if !selfTest { NSApp.activate() }
            return
        }
        if let rule = library.settings.linkRules.first(where: { $0.matches(url) }) {
            if let id = rule.spaceID, let space = library.space(id: id) {
                browser.showWindow(nil)
                browser.switchSpace(to: space, restoring: false)
                browser.openInNewTab(url)
                if !selfTest { NSApp.activate() }
            } else {
                LittleSydoraWindowController.show(url: url, app: self)
            }
        } else if library.settings.linksInLittleSydora {
            LittleSydoraWindowController.show(url: url, app: self)
        } else {
            browser.showWindow(nil)
            browser.openInNewTab(url)
            if !selfTest { NSApp.activate() }
        }
    }

    /// The tab that already shows |url| (the fragment and a trailing slash
    /// do not count). Normal windows share their spaces, so one window's
    /// tabs are all of them.
    func openTab(showing url: String, in browser: BrowserWindowController) -> Item? {
        guard let key = Self.tabKey(url) else { return nil }
        return browser.allTabs.first { $0.kind == .tab && Self.tabKey($0.currentURL) == key }
    }

    static func tabKey(_ url: String) -> String? {
        guard var components = URLComponents(string: url), let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        components.fragment = nil
        components.scheme = components.scheme?.lowercased()
        components.host = host
        while components.path.count > 1 && components.path.hasSuffix("/") { components.path.removeLast() }
        if components.path == "/" { components.path = "" }
        return components.string
    }

    @objc func newLittleSydora(_ sender: Any?) {
        LittleSydoraWindowController.show(url: nil, app: self)
    }

    /// Restarts Sydora (e.g. after turning on AI control).
    func relaunch() {
        library.save()
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", Bundle.main.bundleURL.path]
        try? task.run()
        NSApp.terminate(nil)
    }

    /// Libraries imported before favicons were part of the import.
    private func importArcFaviconsOnce() {
        let key = "didImportArcFavicons"
        guard !UserDefaults.standard.bool(forKey: key), ArcImporter.isAvailable else { return }
        UserDefaults.standard.set(true, forKey: key)
        ArcFavicons.importIcons(for: ArcFavicons.urls(in: library))
    }

    // MARK: Onboarding

    private(set) var onboarding: OnboardingController?

    /// The onboarding: by itself at the first launch, again from Settings ›
    /// Allgemein.
    @objc func showOnboarding(_ sender: Any?) {
        startOnboarding(mode: .rerun)
    }

    @discardableResult
    func startOnboarding(mode: OnboardingController.Mode, arc: OnboardingArcSource = OnboardingArcSource(),
                         focus: Bool = true) -> OnboardingController {
        if let onboarding {
            onboarding.window.makeKeyAndOrderFront(nil)
            return onboarding
        }
        settingsWindow?.orderOut(nil)
        let controller = OnboardingController(app: self, mode: mode, arc: arc, focus: focus && !selfTest)
        onboarding = controller
        controller.present()
        return controller
    }

    func onboardingDidEnd(_ controller: OnboardingController) {
        if onboarding === controller { onboarding = nil }
    }

    private func offerArcImportOnFirstRun() {
        let key = "didOfferArcImport"
        guard !UserDefaults.standard.bool(forKey: key), ArcImporter.isAvailable else { return }
        UserDefaults.standard.set(true, forKey: key)
        let alert = NSAlert()
        alert.messageText = L("Sidebar aus Arc übernehmen?")
        alert.informativeText = L("Sydora kann Spaces, Favoriten, angeheftete Tabs mit Ordnern und offene Tabs aus Arc übernehmen. Arc selbst bleibt unverändert.")
        alert.addButton(withTitle: L("Übernehmen"))
        alert.addButton(withTitle: L("Nicht jetzt"))
        if alert.runModal() == .alertFirstButtonReturn {
            importFromArc(nil)
        }
    }

    // MARK: Menu actions

    @objc func showAbout(_ sender: Any?) {
        AboutWindowController.shared.show(selfTest: selfTest)
    }

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 580),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.title = L("Sydora-Einstellungen")
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(app: self))
            window.center()
            settingsWindow = window
        }
        if selfTest {
            settingsWindow?.orderBack(nil)
        } else {
            settingsWindow?.makeKeyAndOrderFront(nil)
        }
    }

    /// The settings, open on |page|, scrolled to |section| if given.
    func showSettings(page: SettingsPage, section: String? = nil) {
        showSettings(nil)
        settingsWindow?.contentView = NSHostingView(rootView: SettingsView(app: self, page: page, section: section))
    }

    @objc func importFromArc(_ sender: Any?) {
        guard let browser = mainBrowser else { return }
        do {
            let current = Dictionary(library.profiles.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
            let arcProfile = library.settings.arcDefaultProfile ?? "Default"
            let (data, summary) = try ArcImporter.load(known: library.settings.arcProfiles ?? [:], currentProfiles: current,
                                                       defaultDirectory: arcProfile)
            let alert = NSAlert()
            alert.messageText = L("Aus Arc importieren")
            alert.informativeText = L("""
                Sidebar: %lld Space(s), %lld Favoriten, %lld angeheftete Tabs in %lld Ordnern und %lld offene Tabs. \
                Die bisherige Sidebar bleibt als Sicherung erhalten.

                „Alles übernehmen“ holt zusätzlich Logins und Cookies, gespeicherte Passwörter, Verlauf, Website-Daten \
                und die installierten Extensions samt Einstellungen. Dafür startet Sydora neu, Arc muss beendet sein, \
                und macOS fragt einmal nach dem Zugriff auf „Arc Safe Storage“. Bisherige Logins und Website-Daten \
                bleiben ebenfalls als Sicherung erhalten.
                """, summary.spaces, summary.favorites, summary.pinned, summary.folders, summary.today)
            alert.addButton(withTitle: L("Alles übernehmen"))
            alert.addButton(withTitle: L("Nur Sidebar"))
            alert.addButton(withTitle: L("Abbrechen"))
            let choice = alert.runModal()
            guard choice != .alertThirdButtonReturn else { return }
            if choice == .alertFirstButtonReturn, !quitArcIfNeeded() {
                return
            }
            // The library is replaced; further windows would show spaces
            // that no longer exist.
            for other in browsers where other !== browser { other.window?.performClose(nil) }
            library.backUp(before: "Arc-Import")
            browser.prepareForLibraryReplacement()
            library.replace(with: data)
            summary.apply(to: &library.settings)
            ArcFavicons.importIcons(for: ArcFavicons.urls(in: library))
            browser.libraryWasReplaced()
            if choice == .alertFirstButtonReturn {
                library.save()
                ArcProfileImport.scheduleAndRelaunch(profiles: ArcProfileImport.profiles(for: summary.profileDirectories))
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Arc has to be closed so its databases are complete on disk.
    func quitArcIfNeeded() -> Bool {
        quitAppIfNeeded(bundleIDs: [ArcProfileImport.arcBundleID], name: "Arc")
    }

    /// A browser whose logins are imported has to be closed, so its
    /// databases are complete on disk.
    func quitAppIfNeeded(bundleIDs: [String], name: String) -> Bool {
        let running = bundleIDs.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        guard !running.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = L("%@ beenden?", name)
        alert.informativeText = L("%@ läuft noch. Damit Logins und Website-Daten vollständig übernommen werden, muss %@ beendet sein. Deine Tabs in %@ bleiben erhalten.", name, name, name)
        alert.addButton(withTitle: L("%@ beenden", name))
        alert.addButton(withTitle: L("Abbrechen"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        for app in running { app.terminate() }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, running.contains(where: { !$0.isTerminated }) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        if running.contains(where: { !$0.isTerminated }) {
            let failed = NSAlert()
            failed.messageText = L("%@ ließ sich nicht beenden.", name)
            failed.informativeText = L("Bitte beende %@ selbst und starte den Import dann noch einmal.", name)
            failed.runModal()
            return false
        }
        return true
    }

    /// Settings › Import, where the other browsers on this Mac are listed.
    @objc func importFromOtherBrowser(_ sender: Any?) {
        showSettings(page: .importing)
    }

    @objc func backUpArc(_ sender: Any?) {
        do {
            let file = try ArcBackup.make()
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc func installArcExtensions(_ sender: Any?) {
        guard let browser else { return }
        let extensions = ArcExtensions.installed()
        guard !extensions.isEmpty else {
            let alert = NSAlert()
            alert.messageText = L("Keine Extensions in Arc gefunden.")
            alert.runModal()
            return
        }
        browser.addExtensionFolder(extensions)
    }

    @objc func setAsDefaultBrowser(_ sender: Any?) {
        DefaultBrowser.makeDefault { success in
            guard !success else { return }
            let alert = NSAlert()
            alert.messageText = L("Sydora ist nicht Standardbrowser geworden.")
            alert.informativeText = L("macOS hat die Änderung nicht übernommen. Du kannst Sydora auch unter Systemeinstellungen › Schreibtisch & Dock › Standard-Webbrowser auswählen.")
            alert.runModal()
        }
    }

    /// Once, after the first launch: links from other apps are what makes
    /// Sydora your browser.
    private func offerDefaultBrowserOnce() {
        let key = "didOfferDefaultBrowser"
        guard !UserDefaults.standard.bool(forKey: key), !DefaultBrowser.isDefault else { return }
        UserDefaults.standard.set(true, forKey: key)
        let alert = NSAlert()
        alert.messageText = L("Sydora als Standardbrowser verwenden?")
        alert.informativeText = L("Dann öffnen Links aus Mail, Slack und anderen Apps in Sydora, in Little Sydora oder nach deinen Link-Regeln direkt im richtigen Space.")
        alert.addButton(withTitle: L("Als Standard festlegen"))
        alert.addButton(withTitle: L("Nicht jetzt"))
        if alert.runModal() == .alertFirstButtonReturn {
            setAsDefaultBrowser(nil)
        }
    }

    @objc func newTab(_ sender: Any?) { browser?.commandBar.show(mode: .newTab) }
    @objc func openLocation(_ sender: Any?) {
        if let little = LittleSydoraWindowController.current { return little.editAddress() }
        browser?.commandBar.show(mode: .editURL)
    }
    @objc func closeTab(_ sender: Any?) {
        let key = NSApp.keyWindow
        if let key, key === settingsWindow {
            key.close()
        } else if let key, OACPane.closeDevTools(in: key) {
            // ⌘W in a tab's DevTools closes them, not the tab.
        } else if let little = LittleSydoraWindowController.current {
            little.window?.close()
        } else if let key, key.isVisible, !browsers.contains(where: { $0.window === (key.parent ?? key) }) {
            // A window of Chrome's own (DevTools of an extension, a popup).
            key.performClose(nil)
        } else {
            browser?.closeActiveTab()
        }
    }
    /// ⌘⇧T: the last closed tab, or the last closed window if it closed
    /// later, as in Chrome; a Peek card closed after both.
    @objc func reopenTab(_ sender: Any?) {
        // A Peek card closed after the last tab comes back first.
        if let browser, browser.peek.canReopen(newerThan: library.archive.first?.date) {
            return browser.peek.reopen()
        }
        if ClosedWindows.shared.lastIsNewer(than: library.archive), ClosedWindows.shared.reopen(app: self) { return }
        browser?.reopenClosedTab()
    }
    @objc func reopenWindow(_ sender: Any?) { ClosedWindows.shared.reopen(app: self) }
    @objc func newFolder(_ sender: Any?) { browser?.newFolder() }
    @objc func newAgentChat(_ sender: Any?) { mainBrowser?.newAgentChat() }
    @objc func toggleAgents(_ sender: Any?) { mainBrowser?.toggleAgents() }
    @objc func togglePageChat(_ sender: Any?) {
        // Little Sydora has no room for it; "In Space öffnen" first.
        guard LittleSydoraWindowController.current == nil else { return NSSound.beep() }
        browser?.togglePageChat()
    }
    @objc func newSpace(_ sender: Any?) { browser?.addSpace() }
    @objc func editSpace(_ sender: Any?) {
        guard let browser else { return }
        browser.state.editingSpaceID = browser.state.space.id
    }
    @objc func toggleSidebar(_ sender: Any?) { browser?.toggleSidebar() }
    @objc func toggleCapture(_ sender: Any?) {
        // No window counts as private: ⌥⌘A can stop a capture but never start one there.
        CaptureController.shared.toggle(profileID: browser?.state.space.profileID ?? "",
                                        isPrivate: browser?.isPrivate ?? true)
    }
    @objc func toggleLibrary(_ sender: Any?) { browser?.toggleLibrary() }
    @objc func toggleToolbar(_ sender: Any?) { browser?.toggleChromeToolbar() }
    @objc func editBoost(_ sender: Any?) { browser?.editBoost() }
    @objc func showSiteControls(_ sender: Any?) {
        guard let browser, browser.state.activeItem?.kind == .tab else { return }
        if !browser.state.sidebarVisible { browser.toggleSidebar() }
        browser.state.siteControlsVisible = true
    }
    @objc func splitView(_ sender: Any?) { browser?.splitWithNewTab() }
    @objc func unsplitView(_ sender: Any?) { browser?.unsplit() }
    @objc func swapSplit(_ sender: Any?) {
        guard let split = browser?.state.activeItem?.split else { return }
        browser?.swapSplit(split)
    }
    @objc func rotateSplit(_ sender: Any?) {
        guard let split = browser?.state.activeItem?.split else { return }
        browser?.setSplitStacked(split, !split.splitStacked)
    }
    @objc func copyURL(_ sender: Any?) {
        if let little = LittleSydoraWindowController.current { return little.copyLink() }
        browser?.copyURL()
    }
    @objc func reload(_ sender: Any?) {
        if let little = LittleSydoraWindowController.current { return little.reload() }
        browser?.reload()
    }
    @objc func reloadHard(_ sender: Any?) { chromeCommand(.reloadBypassingCache) }
    @objc func goBack(_ sender: Any?) {
        if let little = LittleSydoraWindowController.current { return little.goBack() }
        browser?.goBack()
    }
    @objc func goForward(_ sender: Any?) {
        if let little = LittleSydoraWindowController.current { return little.goForward() }
        browser?.goForward()
    }
    @objc func find(_ sender: Any?) { chromeCommand(.find) }
    @objc func findNext(_ sender: Any?) { chromeCommand(.findNext) }
    @objc func findPrevious(_ sender: Any?) { chromeCommand(.findPrevious) }
    @objc func zoomIn(_ sender: Any?) { chromeCommand(.zoomPlus) }
    @objc func zoomOut(_ sender: Any?) { chromeCommand(.zoomMinus) }
    @objc func zoomReset(_ sender: Any?) { chromeCommand(.zoomNormal) }
    @objc func printPage(_ sender: Any?) { chromeCommand(.print) }
    @objc func setDevToolsDock(_ sender: NSMenuItem) {
        guard DevToolsDock.allCases.indices.contains(sender.tag) else { return }
        library.settings.devToolsDock = DevToolsDock.allCases[sender.tag]
        library.settings.applyToChromium()
        library.setNeedsSave()
    }
    @objc func devTools(_ sender: Any?) {
        if let little = LittleSydoraWindowController.current { return little.showDevTools() }
        // Sydora: DevTools hold their page (no freezing or sleeping) for a while.
        if let tab = browser?.state.activeItem { ResourceGovernor.shared.hold(tab, owner: "devtools", reason: .devtools, for: 30 * 60) }
        browser?.activePane?.showDevTools()
    }
    @objc func viewSource(_ sender: Any?) { chromeCommand(.viewSource) }

    /// A Chrome command for the page in front: Little Sydora or the main window.
    private func chromeCommand(_ command: OACChromeCommand) {
        if let little = LittleSydoraWindowController.current {
            little.runChromeCommand(command)
        } else {
            browser?.runChromeCommand(command)
        }
    }
    @objc func toggleFullScreen(_ sender: Any?) { browser?.window?.toggleFullScreen(nil) }
    @objc func showHistory(_ sender: Any?) { browser?.openChromePage("chrome://history") }
    @objc func showDownloads(_ sender: Any?) { browser?.openChromePage("chrome://downloads") }
    @objc func showPasswords(_ sender: Any?) { browser?.openChromePage("chrome://password-manager") }
    @objc func manageExtensions(_ sender: Any?) { browser?.openChromePage("chrome://extensions") }
    @objc func openWebStore(_ sender: Any?) { browser?.openChromePage("https://chromewebstore.google.com") }
    @objc func chromeSettings(_ sender: Any?) { browser?.openChromePage("chrome://settings") }
    @objc func nextTab(_ sender: Any?) { browser?.selectAdjacentTab(1) }
    @objc func previousTab(_ sender: Any?) { browser?.selectAdjacentTab(-1) }
    @objc func togglePin(_ sender: Any?) {
        if let active = browser?.state.activeItem { browser?.togglePin(active) }
    }
    @objc func addFavorite(_ sender: Any?) {
        if let active = browser?.state.activeItem { browser?.addToFavorites(active) }
    }
    @objc func duplicateTab(_ sender: Any?) {
        if let active = browser?.state.activeItem { browser?.duplicate(active) }
    }
    @objc func selectTab(_ sender: NSMenuItem) { browser?.selectTab(at: sender.tag) }
    @objc func recentTab(_ sender: Any?) { browser?.selectRecentTab(1) }
    @objc func recentTabBack(_ sender: Any?) { browser?.selectRecentTab(-1) }
    @objc func clearToday(_ sender: Any?) { browser?.clearToday() }
    @objc func stopLoading(_ sender: Any?) { browser?.activePane?.stopLoading() }
    @objc func showDownloadsLibrary(_ sender: Any?) { browser?.showLibrary(.downloads) }
    @objc func copyURLAsMarkdown(_ sender: Any?) { browser?.copyURLAsMarkdown() }
    // Sydora: DevTools opened from the menu keep the page awake (a lease).
    @objc func javaScriptConsole(_ sender: Any?) {
        holdForDevTools()
        browser?.runChromeCommand(.devToolsConsole)
    }
    @objc func inspectElement(_ sender: Any?) {
        holdForDevTools()
        browser?.runChromeCommand(.devToolsInspect)
    }
    private func holdForDevTools() {
        guard let tab = browser?.state.activeItem else { return }
        _ = ResourceGovernor.shared.hold(tab, owner: "devtools", reason: .devtools, for: 30 * 60)
    }
    @objc func savePage(_ sender: Any?) { browser?.runChromeCommand(.savePage) }

    @objc func focusSplit(_ sender: NSMenuItem) { browser?.focusSplitPane(sender.tag) }
    @objc func nextSplit(_ sender: Any?) { browser?.focusAdjacentSplitPane(1) }
    @objc func previousSplit(_ sender: Any?) { browser?.focusAdjacentSplitPane(-1) }
    @objc func nextSpace(_ sender: Any?) { browser?.switchSpace(by: 1) }
    @objc func previousSpace(_ sender: Any?) { browser?.switchSpace(by: -1) }
    @objc func selectSpace(_ sender: NSMenuItem) {
        guard let browser, sender.tag < library.spaces.count else { return }
        browser.switchSpace(to: library.spaces[sender.tag])
    }
}

/// The menu bar, with Arc's keyboard shortcuts.
enum MainMenu {
    @MainActor
    static func build(target: AppDelegate) -> NSMenu {
        let main = NSMenu()

        func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
                  tag: Int = 0, toDelegate: Bool = true, hidden: Bool = false) -> NSMenuItem {
            let item = NSMenuItem(title: L(title), action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.tag = tag
            if toDelegate, action != nil { item.target = target }
            if hidden {
                // A second shortcut for the same command.
                item.isHidden = true
                item.allowsKeyEquivalentWhenHidden = true
            }
            return item
        }

        func devToolsDockMenu() -> NSMenuItem {
            let holder = submenu("DevTools anordnen", DevToolsDock.allCases.enumerated().map { index, dock in
                item(dock.title, #selector(AppDelegate.setDevToolsDock(_:)), tag: index)
            })
            holder.submenu?.delegate = DevToolsMenuUpdater.shared
            return holder
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let menu = NSMenu(title: L(title))
            for entry in items { menu.addItem(entry) }
            let holder = NSMenuItem(title: L(title), action: nil, keyEquivalent: "")
            holder.submenu = menu
            return holder
        }

        main.addItem(submenu(Brand.name, [
            item("Über Sydora", #selector(AppDelegate.showAbout(_:))),
            .separator(),
            item("Einstellungen …", #selector(AppDelegate.showSettings(_:)), ","),
            item("Als Standardbrowser festlegen", #selector(AppDelegate.setAsDefaultBrowser(_:))),
            .separator(),
            item("Sydora ausblenden", #selector(NSApplication.hide(_:)), "h", toDelegate: false),
            item("Andere ausblenden", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], toDelegate: false),
            item("Alle einblenden", #selector(NSApplication.unhideAllApplications(_:)), toDelegate: false),
            .separator(),
            item("Sydora beenden", #selector(AppDelegate.quit(_:)), "q"),
        ]))

        main.addItem(submenu("Ablage", [
            item("Neuer Tab", #selector(AppDelegate.newTab(_:)), "t"),
            item("Neues Fenster", #selector(AppDelegate.newWindow(_:)), "n"),
            item("Neues privates Fenster", #selector(AppDelegate.newPrivateWindow(_:)), "n", [.command, .shift]),
            item("Neues Little-Sydora-Fenster", #selector(AppDelegate.newLittleSydora(_:)), "n", [.command, .option]),
            item("Adresse öffnen …", #selector(AppDelegate.openLocation(_:)), "l"),
            item("Neuer Ordner", #selector(AppDelegate.newFolder(_:))),
            item("Neuer Agent-Chat", #selector(AppDelegate.newAgentChat(_:))),
            .separator(),
            item("Tab schließen", #selector(AppDelegate.closeTab(_:)), "w"),
            item("Fenster schließen", #selector(AppDelegate.closeWindow(_:)), "w", [.command, .shift]),
            item("Geschlossenen Tab wieder öffnen", #selector(AppDelegate.reopenTab(_:)), "t", [.command, .shift]),
            item("Geschlossenes Fenster wieder öffnen", #selector(AppDelegate.reopenWindow(_:))),
            item("Heute aufräumen", #selector(AppDelegate.clearToday(_:)), "k", [.command, .shift]),
            .separator(),
            item("Seite sichern unter …", #selector(AppDelegate.savePage(_:)), "s", [.command, .shift]),
            item("Aus Arc importieren …", #selector(AppDelegate.importFromArc(_:))),
            item("Aus anderem Browser importieren …", #selector(AppDelegate.importFromOtherBrowser(_:))),
            .separator(),
            item("Drucken …", #selector(AppDelegate.printPage(_:)), "p"),
        ]))

        main.addItem(submenu("Bearbeiten", [
            item("Widerrufen", Selector(("undo:")), "z", toDelegate: false),
            item("Wiederholen", Selector(("redo:")), "z", [.command, .shift], toDelegate: false),
            .separator(),
            item("Ausschneiden", #selector(NSText.cut(_:)), "x", toDelegate: false),
            item("Kopieren", #selector(NSText.copy(_:)), "c", toDelegate: false),
            item("Einsetzen", #selector(NSText.paste(_:)), "v", toDelegate: false),
            item("Einsetzen und Stil anpassen", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift], toDelegate: false),
            item("Alles auswählen", #selector(NSText.selectAll(_:)), "a", toDelegate: false),
            .separator(),
            item("Suchen …", #selector(AppDelegate.find(_:)), "f"),
            item("Weitersuchen", #selector(AppDelegate.findNext(_:)), "g"),
            item("Rückwärts suchen", #selector(AppDelegate.findPrevious(_:)), "g", [.command, .shift]),
            .separator(),
            item("URL kopieren", #selector(AppDelegate.copyURL(_:)), "c", [.command, .shift]),
            item("URL als Markdown kopieren", #selector(AppDelegate.copyURLAsMarkdown(_:)), "c", [.command, .shift, .option]),
        ]))

        main.addItem(submenu("Ansicht", [
            item("Sidebar ein-/ausblenden", #selector(AppDelegate.toggleSidebar(_:)), "s"),
            CaptureController.shared.styled(item(CaptureControl.menuTitle, #selector(AppDelegate.toggleCapture(_:)), "a", [.command, .option])),
            item("Bibliothek", #selector(AppDelegate.toggleLibrary(_:)), "l", [.command, .shift]),
            item("Bibliothek", #selector(AppDelegate.toggleLibrary(_:)), "b", [.command, .option], hidden: true),
            item("Agents", #selector(AppDelegate.toggleAgents(_:)), "0", .control),
            item("Mit der Seite chatten", #selector(AppDelegate.togglePageChat(_:)), "e"),
            item("Chrome-Toolbar ein-/ausblenden", #selector(AppDelegate.toggleToolbar(_:)), "d", [.command, .shift]),
            item("Boost bearbeiten …", #selector(AppDelegate.editBoost(_:)), "b", [.command, .control]),
            item("Website-Einstellungen …", #selector(AppDelegate.showSiteControls(_:)), "i", [.command, .control]),
            .separator(),
            item("Neu laden", #selector(AppDelegate.reload(_:)), "r"),
            item("Neu laden ohne Cache", #selector(AppDelegate.reloadHard(_:)), "r", [.command, .shift]),
            item("Laden stoppen", #selector(AppDelegate.stopLoading(_:)), "."),
            .separator(),
            item("Vergrößern", #selector(AppDelegate.zoomIn(_:)), "+"),
            item("Vergrößern", #selector(AppDelegate.zoomIn(_:)), "=", hidden: true),
            item("Verkleinern", #selector(AppDelegate.zoomOut(_:)), "-"),
            item("Originalgröße", #selector(AppDelegate.zoomReset(_:)), "0"),
            .separator(),
            item("Entwicklertools", #selector(AppDelegate.devTools(_:)), "i", [.command, .option]),
            devToolsDockMenu(),
            item("Element untersuchen", #selector(AppDelegate.inspectElement(_:)), "c", [.command, .option]),
            item("JavaScript-Konsole", #selector(AppDelegate.javaScriptConsole(_:)), "j", [.command, .option]),
            item("Quelltext anzeigen", #selector(AppDelegate.viewSource(_:)), "u", [.command, .option]),
            .separator(),
            item("Vollbild", #selector(AppDelegate.toggleFullScreen(_:)), "f", [.command, .control]),
        ]))

        main.addItem(submenu("Verlauf", [
            item("Zurück", #selector(AppDelegate.goBack(_:)), "["),
            item("Vorwärts", #selector(AppDelegate.goForward(_:)), "]"),
            .separator(),
            item("Verlauf anzeigen", #selector(AppDelegate.showHistory(_:)), "y"),
            item("Downloads", #selector(AppDelegate.showDownloadsLibrary(_:)), "j", [.command, .shift]),
            item("Alle Downloads", #selector(AppDelegate.showDownloads(_:)), "l", [.command, .option]),
            item("Passwörter", #selector(AppDelegate.showPasswords(_:))),
        ]))

        var tabItems = [
            item("Nächster Tab", #selector(AppDelegate.nextTab(_:)), "\u{F701}", [.command, .option]),
            item("Vorheriger Tab", #selector(AppDelegate.previousTab(_:)), "\u{F700}", [.command, .option]),
            item("Nächster Tab", #selector(AppDelegate.nextTab(_:)), "]", [.command, .shift], hidden: true),
            item("Vorheriger Tab", #selector(AppDelegate.previousTab(_:)), "[", [.command, .shift], hidden: true),
            item("Zuletzt benutzter Tab", #selector(AppDelegate.recentTab(_:)), "\t", .control),
            item("Zuletzt benutzter Tab rückwärts", #selector(AppDelegate.recentTabBack(_:)), "\t", [.control, .shift]),
            .separator(),
            item("Anheften / Lösen", #selector(AppDelegate.togglePin(_:)), "d"),
            item("Zu Favoriten hinzufügen", #selector(AppDelegate.addFavorite(_:))),
            item("Tab duplizieren", #selector(AppDelegate.duplicateTab(_:))),
            .separator(),
        ]
        for index in 0..<9 {
            let entry = item(index == 8 ? L("Letzter Tab") : L("Tab %lld", index + 1), #selector(AppDelegate.selectTab(_:)),
                             "\(index + 1)", tag: index == 8 ? -1 : index)
            entry.allowsKeyEquivalentWhenHidden = true
            tabItems.append(entry)
        }
        let tabsMenu = submenu("Tabs", tabItems)
        tabsMenu.submenu?.delegate = TabsMenuUpdater.shared
        main.addItem(tabsMenu)

        var splitItems = [
            item("Split View", #selector(AppDelegate.splitView(_:)), "=", [.control, .shift]),
            item("Split View aufheben", #selector(AppDelegate.unsplitView(_:)), "-", [.control, .shift]),
            item("Seiten tauschen", #selector(AppDelegate.swapSplit(_:)), "s", [.control, .shift]),
            item("Übereinander anzeigen", #selector(AppDelegate.rotateSplit(_:))),
            .separator(),
            item("Nächste Seite der Split View", #selector(AppDelegate.nextSplit(_:)), "]", [.control, .shift]),
            item("Vorherige Seite der Split View", #selector(AppDelegate.previousSplit(_:)), "[", [.control, .shift]),
        ]
        for index in 0..<4 {
            let entry = item(L("Seite %lld", index + 1), #selector(AppDelegate.focusSplit(_:)), "\(index + 1)", [.control, .shift], tag: index)
            entry.allowsKeyEquivalentWhenHidden = true
            splitItems.append(entry)
        }
        let splitMenu = submenu("Split View", splitItems)
        splitMenu.submenu?.delegate = SplitMenuUpdater.shared
        splitMenu.submenu?.autoenablesItems = false
        main.addItem(splitMenu)

        var spaceItems = [
            item("Nächster Space", #selector(AppDelegate.nextSpace(_:)), "\u{F703}", [.command, .option]),
            item("Vorheriger Space", #selector(AppDelegate.previousSpace(_:)), "\u{F702}", [.command, .option]),
            .separator(),
            item("Neuer Space", #selector(AppDelegate.newSpace(_:))),
            item("Space bearbeiten …", #selector(AppDelegate.editSpace(_:))),
            .separator(),
        ]
        for index in 0..<9 {
            // Shortcuts stay active while hidden; titles follow the spaces.
            let entry = item(L("Space %lld", index + 1), #selector(AppDelegate.selectSpace(_:)), "\(index + 1)", .control, tag: index)
            entry.allowsKeyEquivalentWhenHidden = true
            spaceItems.append(entry)
        }
        let spacesMenu = submenu("Spaces", spaceItems)
        spacesMenu.submenu?.delegate = SpacesMenuUpdater.shared
        main.addItem(spacesMenu)

        main.addItem(submenu("Extensions", [
            item("Extensions verwalten", #selector(AppDelegate.manageExtensions(_:))),
            item("Chrome Web Store", #selector(AppDelegate.openWebStore(_:))),
            item("Extensions aus Arc …", #selector(AppDelegate.installArcExtensions(_:))),
            .separator(),
            item("Browser-Einstellungen", #selector(AppDelegate.chromeSettings(_:))),
        ]))

        let windowMenu = submenu("Fenster", [
            item("Minimieren", #selector(NSWindow.performMiniaturize(_:)), "m", toDelegate: false),
            item("Zoomen", #selector(NSWindow.performZoom(_:)), toDelegate: false),
            .separator(),
            item("Alle nach vorne bringen", #selector(NSApplication.arrangeInFront(_:)), toDelegate: false),
        ])
        main.addItem(windowMenu)
        NSApp.windowsMenu = windowMenu.submenu
        applyShortcuts(main, custom: target.library?.settings.shortcuts ?? [:])
        return main
    }
}

/// A favicon sized for a menu item.
@MainActor
private func menuIcon(for item: Item) -> NSImage? {
    guard let icon = item.favicon ?? FaviconStore.shared.image(forURL: item.currentURL)
        ?? FaviconStore.shared.image(forURL: item.savedURL) else {
        return NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
    }
    let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
        icon.draw(in: rect)
        return true
    }
    return image
}

private func menuTitle(_ text: String) -> String {
    text.count > 60 ? String(text.prefix(57)) + "…" : text
}

/// Ansicht › DevTools anordnen ticks where they open now.
@MainActor
final class DevToolsMenuUpdater: NSObject, NSMenuDelegate {
    static let shared = DevToolsMenuUpdater()

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let dock = (NSApp.delegate as? AppDelegate)?.library.settings.devToolsDock,
              let index = DevToolsDock.allCases.firstIndex(of: dock) else { return }
        for item in menu.items {
            item.state = item.tag == index ? .on : .off
        }
    }
}

/// ⌘1…⌘9 in the Tabs menu show the tabs they jump to.
@MainActor
final class TabsMenuUpdater: NSObject, NSMenuDelegate {
    static let shared = TabsMenuUpdater()

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let browser = (NSApp.delegate as? AppDelegate)?.browser else { return }
        let tabs = browser.orderedTabs
        for item in menu.items where item.action == #selector(AppDelegate.selectTab(_:)) {
            let tab = item.tag < 0 ? (tabs.count > 8 ? tabs.last : nil) : (item.tag < tabs.count ? tabs[item.tag] : nil)
            guard let tab else {
                item.isHidden = true
                continue
            }
            item.isHidden = false
            item.title = menuTitle(tab.displayTitle)
            item.image = menuIcon(for: tab)
            item.state = tab === browser.state.activeItem ? .on : .off
        }
    }
}

/// The Split View menu names the sides that are open and greys out what
/// only works in a split view.
@MainActor
final class SplitMenuUpdater: NSObject, NSMenuDelegate {
    static let shared = SplitMenuUpdater()

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let browser = (NSApp.delegate as? AppDelegate)?.browser else { return }
        let sides = browser.shownTabs.count > 1 ? browser.shownTabs : []
        for item in menu.items {
            switch item.action {
            case #selector(AppDelegate.focusSplit(_:)):
                guard item.tag < sides.count else {
                    item.isHidden = true
                    continue
                }
                let side = sides[item.tag]
                item.isHidden = false
                item.title = menuTitle(side.displayTitle)
                item.image = menuIcon(for: side)
                item.state = side === browser.state.activeItem ? .on : .off
            case #selector(AppDelegate.unsplitView(_:)), #selector(AppDelegate.nextSplit(_:)),
                 #selector(AppDelegate.previousSplit(_:)), #selector(AppDelegate.swapSplit(_:)):
                item.isEnabled = !sides.isEmpty
            case #selector(AppDelegate.rotateSplit(_:)):
                item.isEnabled = !sides.isEmpty
                item.title = browser.state.activeItem?.split?.splitStacked == true ? L("Nebeneinander anzeigen") : L("Übereinander anzeigen")
            case #selector(AppDelegate.splitView(_:)):
                item.isEnabled = browser.state.activeItem != nil && sides.count < 4
            default:
                break
            }
        }
    }
}

/// Shows the real spaces (name, icon, current one checked) in the Spaces
/// menu, like Arc.
@MainActor
final class SpacesMenuUpdater: NSObject, NSMenuDelegate {
    static let shared = SpacesMenuUpdater()

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let app = NSApp.delegate as? AppDelegate, let library = app.library else { return }
        let current = app.browser?.state.space
        for item in menu.items where item.action == #selector(AppDelegate.selectSpace(_:)) {
            guard item.tag < library.spaces.count else {
                item.isHidden = true
                continue
            }
            let space = library.spaces[item.tag]
            item.isHidden = false
            item.title = space.name
            item.state = space === current ? .on : .off
            item.image = NSImage(systemSymbolName: space.icon, accessibilityDescription: nil)
        }
    }
}

/// ⌘← and ⌘→ go back and forward, as in Safari, unless something else
/// uses the keys: in a text field they move to the start or end of the
/// line. Not menu items: Chrome's view hands keys of the menu straight to
/// it, never to the page. A Chromium page decides before the page whether
/// a text field has the focus (pane.mm, HandleKey); a WebKit page hands
/// back the keys it did not use (WebKitPageView).
@MainActor
enum ArrowNavigation {
    /// -1 for ⌘←, 1 for ⌘→, else 0.
    static func direction(of event: NSEvent) -> Int {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              let key = event.charactersIgnoringModifiers?.utf16.first else { return 0 }
        switch Int(key) {
        case NSLeftArrowFunctionKey: return -1
        case NSRightArrowFunctionKey: return 1
        default: return 0
        }
    }

    static func handle(_ event: NSEvent, target: AppDelegate) -> Bool {
        let direction = direction(of: event)
        guard direction != 0 else { return false }
        let responder = (event.window ?? NSApp.keyWindow)?.firstResponder
        if let text = responder as? NSTextView, text.isEditable { return false }
        // The page decides.
        if responder is WKWebView { return false }
        if let responder, NSStringFromClass(type(of: responder)) == "RenderWidgetHostViewCocoa" { return false }
        direction < 0 ? target.goBack(nil) : target.goForward(nil)
        return true
    }
}

/// Sydora's own shortcuts win over the page, like in Arc: a page cannot
/// take ⌘T, ⌘L or ⌃Tab, and Chrome's own meaning of a key (⌘⌥→ switches
/// tabs in Chrome, spaces in Arc) never applies.
@MainActor
enum ShortcutMonitor {
    private static var monitor: Any?

    static func install(target: AppDelegate) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled = MainActor.assumeIsolated { handle(event, target: target) }
            return handled ? nil : event
        }
    }

    /// Runs the Sydora menu command for |event|, if there is one.
    static func handle(_ event: NSEvent, target: AppDelegate) -> Bool {
        // Settings › Tastatur is recording a new shortcut.
        if ShortcutRecorder.shared.capture(event) { return true }
        if ArrowNavigation.handle(event, target: target) { return true }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard !flags.intersection([.command, .control]).isEmpty, NSApp.modalWindow == nil,
              let menu = NSApp.mainMenu, let item = item(in: menu, matching: event, target: target),
              let action = item.action else { return false }
        return NSApp.sendAction(action, to: target, from: item)
    }

    static func item(in menu: NSMenu, matching event: NSEvent, target: AppDelegate) -> NSMenuItem? {
        for item in menu.items {
            if let submenu = item.submenu, let found = self.item(in: submenu, matching: event, target: target) {
                return found
            }
            if item.target === target, !item.keyEquivalent.isEmpty, matches(item, event) {
                return item
            }
        }
        return nil
    }

    /// Compares the unmodified key (so ⌃⇧= is "=" and ⌘⇧[ is "[" on any
    /// keyboard layout) and the exact modifiers.
    static func matches(_ item: NSMenuItem, _ event: NSEvent) -> Bool {
        var key = item.keyEquivalent
        var modifiers = item.keyEquivalentModifierMask.intersection([.command, .control, .option, .shift])
        if key != key.lowercased() {
            modifiers.insert(.shift)
            key = key.lowercased()
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard flags == modifiers else { return false }
        let plain = (event.characters(byApplyingModifiers: []) ?? "").lowercased()
        let ignoring = (event.charactersIgnoringModifiers ?? "").lowercased()
        return key == plain || key == ignoring
    }
}
