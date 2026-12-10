import AppKit
import SydoraIntegrations
import SydoraRuntime
import Observation
import SydoraCore
import SydoraLocalization
import SydoraShared
import SwiftUI

/// Arc's command bar: ⌘T opens a new tab, ⌘L edits the current URL. One
/// field searches open tabs, pinned tabs, history, commands and the web.
@MainActor
final class CommandBarController: NSObject, NSWindowDelegate {
    enum Mode {
        case newTab
        case editURL
        case newSplit(Item)
    }

    private unowned let browser: BrowserWindowController
    private var panel: CommandBarPanel?
    let model: CommandBarModel

    init(browser: BrowserWindowController) {
        self.browser = browser
        model = CommandBarModel(browser: browser)
        super.init()
    }

    var isVisible: Bool { panel?.isVisible == true }

    /// The space's theme, for the bar's card and its selected row.
    var theme: SpaceTheme { browser.theme }

    func show(mode: Mode) {
        guard let window = browser.window else { return }
        model.reset(mode: mode)
        let panel = self.panel ?? makePanel()
        self.panel = panel
        // Light or dark like the space's theme, whose colors it takes.
        panel.appearance = browser.theme.appearance
        let width: CGFloat = min(720, max(480, window.frame.width - 160))
        let content = window.convertToScreen(browser.contentRect)
        let x = content.midX - width / 2
        let top = window.frame.maxY - max(90, window.frame.height * 0.18)
        panel.setFrame(NSRect(x: x, y: top - CommandBarModel.maxHeight, width: width, height: CommandBarModel.maxHeight),
                       display: false)
        if AppPaths.isSelfTest {
            panel.level = .normal
            if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
            panel.order(.above, relativeTo: window.windowNumber)
        } else {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
    }

    func hide() {
        panel?.orderOut(nil)
        browser.state.activeItem?.pane?.focus()
    }

    private func makePanel() -> CommandBarPanel {
        let panel = CommandBarPanel(contentRect: .zero, styleMask: [.borderless, .fullSizeContentView],
                                    backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        // The self-test runs in the background; keep the panel up for screenshots.
        panel.hidesOnDeactivate = !AppPaths.isSelfTest
        panel.delegate = self
        let host = NSHostingView(rootView: CommandBarView(model: model, controller: self))
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }

    func windowDidResignKey(_ notification: Notification) {
        panel?.orderOut(nil)
    }
}

final class CommandBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Model

struct CommandResult: Identifiable {
    enum Icon {
        case item(Item)
        case url(String)
        case symbol(String)
    }

    let id: String
    let icon: Icon
    let title: String
    var subtitle: String?
    var badge: String?
    let action: @MainActor () -> Void

    /// What the field shows while this row is picked with the arrow keys,
    /// like Chrome's address bar: its address or its search text. Commands
    /// and sites to search have none, and the typed text stays.
    @MainActor var fieldText: String? {
        guard let colon = id.firstIndex(of: ":") else { return nil }
        let value = String(id[id.index(after: colon)...])
        switch id[..<colon] {
        case "open", "history", "archive":
            return InternalURL.display(value)
        case "search", "ask", "sitesearch":
            return value
        case "tab":
            if case .item(let item) = icon { return InternalURL.display(item.currentURL) }
            return nil
        default:
            return nil
        }
    }
}

@MainActor @Observable
final class CommandBarModel {
    static let maxHeight: CGFloat = 470

    @ObservationIgnored private unowned let browser: BrowserWindowController
    private(set) var mode: CommandBarController.Mode = .newTab
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            selection = 0
            shownText = nil
            // Only while typing on, not while deleting, as in Chrome.
            if site == nil, query.count > oldValue.count, query.lowercased().hasPrefix(oldValue.lowercased()),
               let found = browser.history.inlineCompletion(for: query, profile: historyProfile),
               found.text.lowercased().hasPrefix(query.lowercased()) {
                completion = InlineCompletion(text: found.text, url: found.url)
            } else {
                completion = nil
            }
            rebuild()
            fetchSuggestions()
        }
    }
    /// Chrome's inline autocompletion: the address filled in after the typed
    /// text, selected, so typing on replaces it.
    private(set) var completion: InlineCompletion?

    struct InlineCompletion: Equatable {
        let text: String
        let url: String
    }

    /// What the field shows: a picked row's text, or the typed text with the
    /// completion after it.
    var fieldText: String {
        if let shownText { return shownText }
        guard let completion else { return query }
        return query + completion.text.dropFirst(query.count)
    }

    /// The completed part of fieldText, which the field selects.
    var completionRange: NSRange? {
        guard shownText == nil, let completion else { return nil }
        let typed = (query as NSString).length
        return NSRange(location: typed, length: max(0, (fieldText as NSString).length - typed))
    }

    /// → or End: the completed address becomes the typed text.
    func acceptCompletion() -> Bool {
        guard shownText == nil, let completion else { return false }
        query = completion.text
        return true
    }

    /// Backspace removes the completion first, as in Chrome.
    func dropCompletion() -> Bool {
        guard shownText == nil, completion != nil else { return false }
        completion = nil
        rebuild()
        return true
    }
    /// The picked row's text, shown in the field instead of the typed one
    /// while the arrow keys go through the results.
    private(set) var shownText: String?
    private(set) var results: [CommandResult] = []
    var selection = 0
    /// The site being searched after "yt" + Tab; shown as a chip.
    private(set) var site: SiteSearch?
    /// Bumped to make the field select its text (⌘L).
    private(set) var selectAllToken = 0
    @ObservationIgnored private var suggestions: [String] = []
    @ObservationIgnored private var suggestionTask: Task<Void, Never>?

    init(browser: BrowserWindowController) {
        self.browser = browser
    }

    var placeholder: String {
        if let site { return L("%@ durchsuchen", site.name) }
        return switch mode {
        case .newTab: L("Suchen oder URL eingeben …")
        case .editURL: L("URL bearbeiten …")
        case .newSplit: L("Neben dem aktuellen Tab öffnen …")
        }
    }

    func reset(mode: CommandBarController.Mode) {
        self.mode = mode
        site = nil
        suggestions = []
        if case .editURL = mode, let url = browser.state.activeItem?.currentURL {
            query = InternalURL.display(url)
            selectAllToken += 1
        } else {
            query = ""
        }
        selection = 0
        shownText = nil
        rebuild()
    }

    /// The mouse picks a row; the field keeps (or gets back) the typed text.
    func hover(_ index: Int) {
        selection = index
        shownText = nil
    }

    /// Tab: searches the site the input names (keyword or name), like
    /// Arc. Returns false when there is none, so Tab moves the selection.
    func tab() -> Bool {
        guard site == nil, let candidate = siteCandidate(query.trimmingCharacters(in: .whitespaces)) else { return false }
        enterSite(candidate)
        return true
    }

    func enterSite(_ candidate: SiteSearch) {
        site = candidate
        suggestions = []
        query = ""
        selection = 0
        rebuild()
    }

    /// Backspace in the empty field leaves the site search.
    func leaveSite() -> Bool {
        guard site != nil, query.isEmpty else { return false }
        site = nil
        rebuild()
        return true
    }

    /// An exact keyword wins; otherwise a site whose name starts with the input.
    private func siteCandidate(_ text: String) -> SiteSearch? {
        let lower = text.lowercased()
        guard !lower.isEmpty, !lower.contains(" ") else { return nil }
        let sites = browser.library.settings.siteSearches
        if let exact = sites.first(where: { $0.keyword.lowercased() == lower || $0.name.lowercased() == lower }) {
            return exact
        }
        guard lower.count >= 2 else { return nil }
        return sites.first { $0.name.lowercased().hasPrefix(lower) }
    }

    func moveSelection(_ delta: Int) {
        guard !results.isEmpty else { return }
        selection = (selection + delta + results.count) % results.count
        // The first row is what was typed; the others put their text in.
        shownText = selection == 0 ? nil : results[selection].fieldText
    }

    /// Esc while going through the results: the typed text again. False when
    /// it already shows, so Esc closes the bar.
    func restoreTyped() -> Bool {
        guard shownText != nil || selection != 0 else { return false }
        selection = 0
        shownText = nil
        return true
    }

    func run(_ index: Int? = nil) {
        let index = index ?? selection
        guard results.indices.contains(index) else { return }
        let action = results[index].action
        browser.commandBar.hide()
        action()
    }

    // MARK: Results

    private func rebuild() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var results: [CommandResult] = []
        var seenURLs = Set<String>()

        if let site {
            self.results = siteResults(site, text)
            selection = min(selection, max(0, self.results.count - 1))
            return
        }

        if text.isEmpty {
            results += recentTabs()
            self.results = results
            return
        }

        // "new doc", "neues ticket" …: the new document is the first row.
        let creates = QuickCreate.matching(text) { [browser] in
            QuickCreate.jiraHost(in: browser.history.search("atlassian.net", in: .profile(browser.state.space.profileID), limit: 3)
                .map(\.url))
        }
        if !creates.isEmpty {
            completion = nil
            for create in creates.prefix(4) {
                results.append(CommandResult(id: "create:\(create.url)", icon: .url(create.icon), title: create.title,
                                             subtitle: Self.shortURL(create.url), badge: L("Erstellen"),
                                             action: { [unowned self] in self.open(create.url) }))
                seenURLs.insert(create.url)
            }
        }

        if let completion {
            let url = completion.url
            results.append(CommandResult(id: "open:\(url)", icon: .url(url), title: completion.text,
                                         subtitle: modeVerb, action: { [unowned self] in self.open(url) }))
            seenURLs.insert(url)
        }
        if let url = Self.url(fromInput: text) {
            if !seenURLs.contains(url) {
                results.append(CommandResult(id: "open:\(url)", icon: .url(url), title: InternalURL.display(url),
                                             subtitle: modeVerb, action: { [unowned self] in self.open(url) }))
                seenURLs.insert(url)
            }
        } else if let ask = askResult(text) {
            // Sydora: Enter searches; the chat is its own row below, picked
            // on purpose. What was typed is never sent to a chat by guessing
            // that it reads like a question (IDENTITY-ISOLATION.md, egress).
            results += [searchResult(text), ask]
        } else {
            results.append(searchResult(text))
        }
        if Self.url(fromInput: text) == nil, let agent = agentResult(text) {
            results.append(agent)
        }
        if let candidate = siteCandidate(text) {
            results.append(CommandResult(id: "site:\(candidate.id)", icon: .url(candidate.url), title: L("%@ durchsuchen", candidate.name),
                                         subtitle: candidate.keyword.isEmpty ? nil : L("Kürzel: %@", candidate.keyword), badge: L("Tab"),
                                         action: { [unowned self] in self.enterSite(candidate) }))
        }

        let tabs = matchingTabs(text).prefix(5)
        for item in tabs {
            seenURLs.insert(item.currentURL)
            results.append(tabResult(item))
        }
        for chat in matchingAgentChats(text).prefix(3) {
            results.append(CommandResult(id: "tab:\(chat.id)", icon: .symbol("sparkles"), title: chat.displayTitle,
                                         subtitle: L("Agent-Chat"), badge: L("Zum Chat wechseln"),
                                         action: { [unowned self] in self.browser.select(chat) }))
        }

        for command in matchingCommands(text).prefix(3) {
            results.append(command)
        }
        // Your Claude Code skills and commands, run on the page; first when typed with "/".
        let skills = ClaudeSkills.commandResults(text, browser: browser)
        results.insert(contentsOf: skills, at: text.hasPrefix("/") ? 0 : results.count)

        for entry in browser.history.search(text, in: historyScope, limit: 8) where !seenURLs.contains(entry.url) {
            guard let row = historyResult(entry) else { continue }
            seenURLs.insert(entry.url)
            results.append(row)
            if results.count >= 12 { break }
        }

        let archived = browser.library.archive.filter {
            matches(text, $0.title, $0.url) && !seenURLs.contains($0.url) && isInScope(archived: $0)
        }
        for tab in archived.prefix(2) {
            seenURLs.insert(tab.url)
            results.append(CommandResult(id: "archive:\(tab.url)", icon: .url(tab.url), title: tab.title,
                                         subtitle: L("Archiviert · %@", Self.shortURL(tab.url)),
                                         action: { [unowned self] in self.open(tab.url) }))
        }

        if Self.url(fromInput: text) == nil {
            for suggestion in suggestions.prefix(4) where suggestion.lowercased() != text.lowercased() {
                results.append(searchResult(suggestion))
            }
        }
        self.results = results
        selection = min(selection, max(0, results.count - 1))
    }

    private func siteResults(_ site: SiteSearch, _ text: String) -> [CommandResult] {
        guard !text.isEmpty else { return [] }
        var results = [CommandResult(id: "sitesearch:\(text)", icon: .url(site.url), title: text,
                                     subtitle: L("%@ durchsuchen", site.name),
                                     action: { [unowned self] in self.open(site.url(for: text)) })]
        let host = site.host.replacingOccurrences(of: "www.", with: "")
        for entry in browser.history.search(text, in: historyScope, limit: 20) where !host.isEmpty && entry.url.contains(host) {
            guard let row = historyResult(entry) else { continue }
            results.append(row)
            if results.count >= 5 { break }
        }
        for suggestion in suggestions.prefix(5) where suggestion.lowercased() != text.lowercased() {
            results.append(CommandResult(id: "sitesearch:\(suggestion)", icon: .symbol("magnifyingglass"), title: suggestion,
                                         subtitle: L("%@ durchsuchen", site.name),
                                         action: { [unowned self] in self.open(site.url(for: suggestion)) }))
        }
        return results
    }

    private var modeVerb: String {
        switch mode {
        case .newTab: L("In neuem Tab öffnen")
        case .editURL: L("Öffnen")
        case .newSplit: L("In Split View öffnen")
        }
    }

    /// A new chat on Claude or ChatGPT with the input as the question.
    /// Sydora: the question is put into the address only when this row is
    /// run; while typing the row shows a symbol, so nothing is fetched from
    /// the chat's site (not even its icon). Not offered in a private
    /// window, whose question would go to the chat signed in elsewhere.
    private func askResult(_ text: String) -> CommandResult? {
        let chat = browser.library.settings.askAI
        guard !browser.isPrivate, chat != .off else { return nil }
        return CommandResult(id: "ask:\(text)", icon: .symbol("bubble.left.and.text.bubble.right"), title: text,
                             subtitle: L("%@ fragen", chat.name),
                             action: { [unowned self] in
                                 if let url = chat.url(for: text) { self.open(url) }
                             })
    }

    // MARK: Profiles (sydora/docs/IDENTITY-ISOLATION.md)

    /// The profile whose pages this window's command bar reads; "" in a
    /// private window, which reads none.
    private var historyProfile: String {
        browser.isPrivate ? "" : browser.state.space.profileID
    }

    /// Only the current profile, unless the user chose every profile.
    private var historyScope: History.Scope {
        guard !browser.isPrivate, browser.library.settings.historyAcrossProfiles else { return .profile(historyProfile) }
        return .allProfiles
    }

    private var acrossProfiles: Bool { historyScope == .allProfiles }

    private func isInScope(archived tab: ArchivedTab) -> Bool {
        if acrossProfiles { return true }
        // A closed tab from before spaces were noted belongs to no known profile.
        guard let id = tab.spaceID, let space = browser.library.space(id: id) else { return false }
        return space.profileID == historyProfile
    }

    /// A page from the history. One visited in another profile (only shown
    /// when the user chose every profile) opens in a space of that profile,
    /// so it is not loaded signed in as someone else; nil when that profile
    /// has no space to open it in.
    private func historyResult(_ entry: History.Entry) -> CommandResult? {
        var other: Space?
        if entry.profile != historyProfile {
            other = browser.library.spaces.first { $0.profileID == entry.profile }
            if other == nil { return nil }
        }
        let subtitle = other.map { L("%@ · %@", $0.name, Self.shortURL(entry.url)) } ?? Self.shortURL(entry.url)
        return CommandResult(id: "history:\(entry.url)", icon: .url(entry.url),
                             title: entry.title.isEmpty ? entry.url : entry.title, subtitle: subtitle,
                             action: { [unowned self] in
                                 if let other {
                                     self.browser.switchSpace(to: other)
                                     self.browser.openInNewTab(entry.url)
                                 } else {
                                     self.open(entry.url)
                                 }
                             })
    }

    /// A new agent chat (Claude Code in the sidebar) with the input as its
    /// first message.
    private func agentResult(_ text: String) -> CommandResult? {
        guard case .newTab = mode, browser.library.settings.agentChatsOn, !browser.isStandalone else { return nil }
        return CommandResult(id: "agent:\(text)", icon: .symbol("sparkles"), title: text, subtitle: L("Agent-Chat starten"),
                             action: { [unowned self] in self.browser.newAgentChat(prompt: text) })
    }

    private func matchingAgentChats(_ text: String) -> [Item] {
        guard !browser.isStandalone else { return [] }
        let items: [Item] = browser.library.spaces.flatMap { space -> [Item] in
            let all: [Item] = space.pinned.allItems + space.today.allItems
            return all.filter { $0.kind == .agent }
        }
        let matching: [Item] = items.filter { matches(text, $0.displayTitle) }
        return matching.sorted { (a: Item, b: Item) -> Bool in a.lastActiveAt > b.lastActiveAt }
    }

    private func searchResult(_ text: String) -> CommandResult {
        let engine = browser.library.settings.searchEngine
        let url = engine.url(for: text)
        return CommandResult(id: "search:\(text)", icon: .symbol("magnifyingglass"), title: text,
                             subtitle: L("%@-Suche", engine.name), action: { [unowned self] in self.open(url) })
    }

    private func tabResult(_ item: Item) -> CommandResult {
        let space = browser.library.space(containing: item)
        var subtitle = Self.shortURL(item.currentURL)
        if let space, space !== browser.state.space {
            subtitle = space.name + " · " + subtitle
        }
        let isOpen = item.pane != nil || item.role == .today
        return CommandResult(id: "tab:\(item.id)", icon: .item(item), title: item.displayTitle, subtitle: subtitle,
                             badge: L(isOpen ? "Zu Tab wechseln" : "Öffnen"),
                             action: { [unowned self] in self.switchTo(item) })
    }

    private func recentTabs() -> [CommandResult] {
        let space = browser.state.space
        let tabs = (space.today.allTabs + space.pinned.allTabs.filter { $0.pane != nil })
            .filter { $0 !== browser.state.activeItem }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
        return tabs.prefix(6).map(tabResult)
    }

    private func matchingTabs(_ text: String) -> [Item] {
        if browser.isStandalone {
            // Library tabs would move into the private or separate window.
            return browser.state.space.today.allTabs.filter { matches(text, $0.displayTitle, $0.currentURL) }
        }
        let profileFavorites = browser.library.profile(id: browser.state.space.profileID).favorites.allTabs
        // Sydora: other spaces of the same profile; every profile only when chosen.
        let spaces = [browser.state.space] + browser.library.spaces.filter {
            $0 !== browser.state.space && (acrossProfiles || $0.profileID == browser.state.space.profileID)
        }
        let all = profileFavorites + spaces.flatMap { $0.today.allTabs + $0.pinned.allTabs }
        return all.filter { matches(text, $0.displayTitle, $0.currentURL) || matches(text, $0.savedTitle, $0.savedURL) }
            .sorted { lhs, rhs in
                // Open tabs first, then the current space, then recency.
                let lhsOpen = lhs.pane != nil, rhsOpen = rhs.pane != nil
                if lhsOpen != rhsOpen { return lhsOpen }
                return lhs.lastActiveAt > rhs.lastActiveAt
            }
    }

    private func matches(_ text: String, _ fields: String...) -> Bool {
        let haystack = fields.joined(separator: " ").lowercased()
        return text.lowercased().split(separator: " ").allSatisfy { haystack.contains($0) }
    }

    private func open(_ url: String) {
        // A share link (docs/sharing.md) is added, not loaded.
        if let parsed = URL(string: url), let link = ShareURL(url: parsed), let app = NSApp.delegate as? AppDelegate {
            ShareWindows.open(link, app: app)
            return
        }
        // Chrome's About page is Sydora's About window, not a tab.
        if OACPane.isAboutPageURL(InternalURL.resolve(url)) {
            (NSApp.delegate as? AppDelegate)?.showAbout(nil)
            return
        }
        switch mode {
        case .newTab:
            browser.openInNewTab(url)
        case .editURL:
            browser.open(url, inNewTab: false)
        case .newSplit(let base):
            let item = browser.openInNewTab(url, after: base, select: false)
            browser.split(item, with: base)
            // The split had no room left: the page is shown on its own.
            if item.split == nil { browser.select(item) }
        }
    }

    private func switchTo(_ item: Item) {
        if case .newSplit(let base) = mode, item.kind == .tab, item.split == nil, item.role == .today {
            browser.split(item, with: base)
        } else {
            browser.select(item)
        }
    }

    // MARK: Commands

    private func matchingCommands(_ text: String) -> [CommandResult] {
        let browser = self.browser
        let active = browser.state.activeItem
        // The third value is the menu command whose shortcut the badge shows.
        typealias Command = (String, String, Selector?, @MainActor () -> Void)
        var commands: [Command] = [
            ("Neuer Space", "plus.square.on.square", nil, { browser.addSpace() }),
            ("Little Sydora", "macwindow.on.rectangle", #selector(AppDelegate.newLittleSydora(_:)), {
                if let app = NSApp.delegate as? AppDelegate { LittleSydoraWindowController.show(url: nil, app: app) }
            }),
            ("Space bearbeiten", "paintpalette", nil, { browser.state.editingSpaceID = browser.state.space.id }),
            ("Neues Profil", "person.crop.circle.badge.plus", nil, {
                if let profile = ProfileDialog.run(library: browser.library, over: browser.window) {
                    browser.setProfile(profile.id, for: browser.state.space)
                }
            }),
            ("Neuer Ordner", "folder.badge.plus", nil, { browser.newFolder() }),
            ("Split View", "rectangle.split.2x1", #selector(AppDelegate.splitView(_:)), { browser.splitWithNewTab() }),
            ("Sidebar ein-/ausblenden", "sidebar.left", #selector(AppDelegate.toggleSidebar(_:)), { browser.toggleSidebar() }),
            ("Chrome-Toolbar ein-/ausblenden", "menubar.rectangle", #selector(AppDelegate.toggleToolbar(_:)), { browser.toggleChromeToolbar() }),
            ("Geschlossenen Tab wiederherstellen", "arrow.uturn.backward", #selector(AppDelegate.reopenTab(_:)), { browser.reopenClosedTab() }),
            ("Heute aufräumen", "archivebox", #selector(AppDelegate.clearToday(_:)), { browser.clearToday() }),
            ("Extensions verwalten", "puzzlepiece.extension", nil, { browser.openChromePage("chrome://extensions") }),
            ("Chrome Web Store", "bag", nil, { browser.openChromePage("https://chromewebstore.google.com") }),
            ("Verlauf", "clock", #selector(AppDelegate.showHistory(_:)), { browser.openChromePage("chrome://history") }),
            ("Downloads", "arrow.down.circle", #selector(AppDelegate.showDownloads(_:)), { browser.openChromePage("chrome://downloads") }),
            ("Passwörter", "key", nil, { browser.openChromePage("chrome://password-manager") }),
            ("Browser-Einstellungen", "gearshape.2", nil, { browser.openChromePage("chrome://settings") }),
            ("Sydora-Einstellungen", "gearshape", #selector(AppDelegate.showSettings(_:)), { (NSApp.delegate as? AppDelegate)?.showSettings(nil) }),
            ("Aus Arc importieren", "square.and.arrow.down", nil, { (NSApp.delegate as? AppDelegate)?.importFromArc(nil) }),
            ("Aus anderem Browser importieren", "square.and.arrow.down", nil, { (NSApp.delegate as? AppDelegate)?.importFromOtherBrowser(nil) }),
        ]
        if !ClosedWindows.shared.isEmpty {
            let reopen: Command = ("Geschlossenes Fenster wieder öffnen", "macwindow.badge.plus", nil, {
                if let app = NSApp.delegate as? AppDelegate { ClosedWindows.shared.reopen(app: app) }
            })
            commands.append(reopen)
        }
        if browser.library.settings.agentChatsOn, !browser.isStandalone {
            let agent: Command = ("Neuer Agent-Chat", "sparkles", nil, { browser.newAgentChat() })
            let agents: Command = ("Agents", "sparkles", #selector(AppDelegate.toggleAgents(_:)), { browser.toggleAgents() })
            commands += [agent, agents]
        }
        if !browser.isStandalone {
            let brief: Command = ("Morning Brief jetzt erstellen", "sun.horizon", nil, { MorningBrief.shared.run(in: browser, manual: true) })
            let tidy: Command = ("Tabs mit KI aufräumen", "wand.and.stars", nil, { browser.tidyTabsWithAI() })
            commands += [brief, tidy]
        }
        if let active, active.kind == .tab {
            var tabCommands: [Command] = [
                ("URL kopieren", "link", #selector(AppDelegate.copyURL(_:)), { browser.copyURL() }),
                ("Entwicklertools", "hammer", #selector(AppDelegate.devTools(_:)), {
                    ResourceGovernor.shared.hold(active, owner: "devtools", reason: .devtools, for: 30 * 60)  // Sydora
                    active.pane?.showDevTools()
                }),
                ("Neu laden", "arrow.clockwise", #selector(AppDelegate.reload(_:)), { active.pane?.reload() }),
                ("Tab duplizieren", "plus.square.on.square", nil, { browser.duplicate(active) }),
                ("Boost bearbeiten", "paintbrush", #selector(AppDelegate.editBoost(_:)), { browser.editBoost() }),
            ]
            // Private and separate windows keep no pinned tabs or favorites.
            if !browser.isStandalone {
                let bookmarkCommands: [Command] = [
                    (active.role == .today ? "Tab anheften" : "Tab lösen", "pin", #selector(AppDelegate.togglePin(_:)), { browser.togglePin(active) }),
                    ("Zu Favoriten hinzufügen", "star", nil, { browser.addToFavorites(active) }),
                ]
                tabCommands.insert(contentsOf: bookmarkCommands, at: 1)
            }
            commands += tabCommands
            // Sydora: work Sydora cannot see stays loaded on request (TabProtection).
            if active.pane != nil || active.isAsleep {
                let keepAwake: Command = (active.keptAwakeByUser ? "Tab darf wieder schlafen" : "Tab wach halten",
                                          active.keptAwakeByUser ? "moon.zzz" : "bolt.shield", nil,
                                          { browser.toggleKeepAwake(active) })
                commands.append(keepAwake)
            }
            if active.split != nil {
                let unsplit: Command = ("Split View aufheben", "rectangle", #selector(AppDelegate.unsplitView(_:)), { browser.unsplit() })
                commands.append(unsplit)
            }
        }
        // Sydora: pages of the old shared history that no profile could be
        // shown to own are only reached by the user's choice.
        if !browser.isPrivate, browser.history.unattributedCount > 0 {
            let profile = browser.state.space.profileID
            commands += [
                ("Verlauf ohne Profil diesem Profil zuordnen", "clock.arrow.circlepath", nil, { @MainActor in
                    let moved = browser.history.adoptUnattributed(into: profile)
                    browser.showToast(L("%d Seiten zugeordnet", moved))
                }),
                ("Verlauf ohne Profil löschen", "trash", nil, { @MainActor in
                    browser.history.discardUnattributed()
                    browser.showToast(L("Verlauf ohne Profil gelöscht"))
                }),
            ]
        }
        for space in browser.library.spaces where space !== browser.state.space && !browser.isStandalone {
            let switchSpace: Command = (L("Zu Space „%@“ wechseln", space.name), "square.stack", nil, { browser.switchSpace(to: space) })
            commands.append(switchSpace)
        }
        let needle = text.lowercased()
        let localized = commands.map { title, symbol, action, run in
            (L(title), symbol, action, run)
        }
        return localized
            .filter { title, _, _, _ in
                let lower = title.lowercased()
                return lower.hasPrefix(needle) || lower.split(separator: " ").contains { $0.hasPrefix(needle) }
                    || (needle.count >= 3 && lower.contains(needle))
            }
            .map { title, symbol, menuAction, action in
                CommandResult(id: "command:\(title)", icon: .symbol(symbol), title: title,
                              badge: menuAction.flatMap(Self.shortcut(for:)), action: action)
            }
    }

    /// The shortcut of the menu command |action| as the menu shows it
    /// (⇧⌘D), so a badge never names another key than the menu.
    static func shortcut(for action: Selector) -> String? {
        func find(in menu: NSMenu) -> NSMenuItem? {
            for item in menu.items {
                if let found = item.submenu.flatMap(find(in:)) { return found }
                // Hidden items are second shortcuts for a command (⌥⌘B).
                if item.action == action, !item.isHidden, !item.keyEquivalent.isEmpty { return item }
            }
            return nil
        }
        guard let menu = NSApp.mainMenu, let item = find(in: menu) else { return nil }
        var key = item.keyEquivalent
        var modifiers = item.keyEquivalentModifierMask
        if key != key.lowercased() {
            modifiers.insert(.shift)
            key = key.lowercased()
        }
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let keys = ["\u{F700}": "↑", "\u{F701}": "↓", "\u{F702}": "←", "\u{F703}": "→", "\t": "⇥", "\r": "↩"]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + (keys[key] ?? key.uppercased())
    }

    // MARK: Suggestions

    /// Remote suggestions are opt-in (Settings › Suchvorschläge, off by
    /// default): until then nothing typed here leaves the Mac before the
    /// user confirms a search. Even when on, QueryEgress keeps paths,
    /// commands, addresses, secrets and the user's own names local, and the
    /// request is a public one: no profile's cookies
    /// (sydora/docs/PRIVACY-CONSTITUTION.md, PRIV-SEARCH-1/2).
    private func fetchSuggestions() {
        suggestionTask?.cancel()
        let text = query.trimmingCharacters(in: .whitespaces)
        let settings = browser.library.settings
        guard settings.searchSuggestions, site == nil, Self.url(fromInput: text) == nil,
              QueryEgress.mayLeave(text, localNames: localNames()),
              let endpoint = Self.suggestionURL(for: text, engine: settings.searchEngine) else {
            suggestions = []
            return
        }
        suggestionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled,
                  case (let data?, 200) = await ChromiumFetch.publicResource(endpoint),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  json.count > 1, let list = json[1] as? [String],
                  !Task.isCancelled, let self, self.query.trimmingCharacters(in: .whitespaces) == text
            else { return }
            self.suggestions = Array(list.prefix(8))
            self.rebuild()
        }
    }

    /// Names that are the user's own: spaces, folders and agent chats.
    private func localNames() -> [String] {
        let library = browser.library
        var names = library.spaces.map(\.name)
        for space in library.spaces {
            for item in space.pinned.allItems + space.today.allItems where item.kind != .tab {
                names.append(item.displayTitle)
            }
        }
        return names
    }

    /// The engine's own suggestions (from its OpenSearch description), so
    /// what is typed goes to no other company than the one searched.
    static func suggestionURL(for text: String, engine: Settings.SearchEngine) -> URL? {
        let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=?#"))) ?? text
        return switch engine {
        case .google: URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&q=\(q)")
        case .duckDuckGo: URL(string: "https://duckduckgo.com/ac/?type=list&q=\(q)")
        case .ecosia: URL(string: "https://ac.ecosia.org/autocomplete?type=list&q=\(q)")
        case .bing: URL(string: "https://api.bing.com/osjson.aspx?query=\(q)")
        case .kagi: URL(string: "https://kagisuggest.com/api/autosuggest?q=\(q)")
        }
    }

    // MARK: URL parsing

    /// Turns typed input into a URL if it looks like one.
    static func url(fromInput input: String) -> String? {
        let text = InternalURL.resolve(input.trimmingCharacters(in: .whitespaces))
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let lower = text.lowercased()
        for scheme in ["http://", "https://", "chrome://", "chrome-extension://", "file://", "about:", "data:", "view-source:"]
            where lower.hasPrefix(scheme) {
            return text
        }
        let hostPart = String(lower.split(separator: "/", maxSplits: 1).first ?? "")
        let host = String(hostPart.split(separator: ":").first ?? "")
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host.hasSuffix(".test") {
            return "http://" + text
        }
        if host.split(separator: ".").count == 4, host.split(separator: ".").allSatisfy({ Int($0) != nil }) {
            return "http://" + text
        }
        let labels = host.split(separator: ".")
        if labels.count >= 2, let tld = labels.last, tld.count >= 2, tld.allSatisfy(\.isLetter),
           labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) {
            return "https://" + text
        }
        return nil
    }

    static func shortURL(_ url: String) -> String {
        var text = InternalURL.display(url)
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }
}

/// Chrome's internal pages (chrome://history, chrome://settings, …) are
/// shown as sydora:// in Sydora's own UI, and typed sydora:// URLs open
/// them. Chrome's toolbar inside a tab keeps showing chrome://.
enum InternalURL {
    static func display(_ url: String) -> String {
        url.hasPrefix("chrome://") ? "sydora://" + url.dropFirst("chrome://".count) : url
    }

    static func resolve(_ url: String) -> String {
        url.lowercased().hasPrefix("sydora://") ? "chrome://" + url.dropFirst("sydora://".count) : url
    }
}

// MARK: - View

struct CommandBarView: View {
    let model: CommandBarModel
    unowned let controller: CommandBarController
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let theme = controller.theme
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .opacity(0.6)
                    if let site = model.site {
                        Text(site.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(0.22)))
                    }
                    CommandField(model: model, controller: controller)
                        .frame(height: 24)
                }
                .padding(.horizontal, 18)
                .frame(height: 56)

                if !model.results.isEmpty {
                    Divider().opacity(0.6)
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 2) {
                                ForEach(Array(model.results.enumerated()), id: \.element.id) { index, result in
                                    CommandResultRow(result: result, isSelected: index == model.selection,
                                                     selectionFill: theme.surfaceSelection)
                                        .id(index)
                                        .contentShape(Rectangle())
                                        .onTapGesture { model.run(index) }
                                        .onHover { if $0 { model.hover(index) } }
                                }
                            }
                            .padding(8)
                        }
                        .scrollIndicators(.never)
                        .frame(maxHeight: CommandBarModel.maxHeight - 110)
                        .fixedSize(horizontal: false, vertical: true)
                        .onChange(of: model.selection) { _, selection in
                            proxy.scrollTo(selection)
                        }
                    }
                }
            }
            .foregroundStyle(theme.surfaceText)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 14).fill(theme.surface.opacity(0.9)))
                    .shadow(color: .black.opacity(0.35), radius: 24, y: 10))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .environment(\.colorScheme, theme.colorScheme)
            .tint(theme.accent)
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 40)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct CommandResultRow: View {
    let result: CommandResult
    let isSelected: Bool
    var selectionFill = Color.primary.opacity(0.13)

    var body: some View {
        HStack(spacing: 12) {
            icon
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(isSymbol ? 0.08 : 0)))
            VStack(alignment: .leading, spacing: 1) {
                Text(result.title).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                if let subtitle = result.subtitle {
                    Text(subtitle).font(.system(size: 11.5)).opacity(0.55).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let badge = result.badge {
                HStack(spacing: 8) {
                    Text(badge).font(.system(size: 11.5, weight: .medium)).opacity(isSelected ? 0.85 : 0.45)
                    if badge == "Zu Tab wechseln" || badge == "Öffnen" {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 22, height: 22)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(isSelected ? 0.9 : 0.1)))
                            .foregroundStyle(isSelected ? Color(nsColor: .windowBackgroundColor) : .primary)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 42)
        .background(RoundedRectangle(cornerRadius: 9).fill(isSelected ? selectionFill : .clear))
    }

    private var isSymbol: Bool {
        if case .symbol = result.icon { return true }
        return false
    }

    @ViewBuilder private var icon: some View {
        switch result.icon {
        case .item(let item):
            FaviconView(item: item, size: 18)
        case .url(let url):
            // Typed and not confirmed: a stored icon or none, never a fetch.
            if let image = FaviconStore.shared.localImage(forURL: url) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(width: 18, height: 18)
            } else {
                Image(systemName: "globe").font(.system(size: 13)).opacity(0.7)
            }
        case .symbol(let name):
            Image(systemName: name).font(.system(size: 12, weight: .medium)).opacity(0.8)
        }
    }
}

/// The text field, as AppKit for reliable arrow/return/escape handling.
private struct CommandField: NSViewRepresentable {
    let model: CommandBarModel
    unowned let controller: CommandBarController

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 18, weight: .regular)
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.placeholderString = model.placeholder
        let text = model.fieldText
        if field.stringValue != text {
            field.stringValue = text
            // Typing goes on from the end, as in Chrome, over the completed
            // part, which is selected.
            field.currentEditor()?.selectedRange = model.completionRange
                ?? NSRange(location: (text as NSString).length, length: 0)
        }
        if context.coordinator.selectAllToken != model.selectAllToken || field.window?.firstResponder !== field.currentEditor() {
            context.coordinator.selectAllToken = model.selectAllToken
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, controller: controller)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let model: CommandBarModel
        unowned let controller: CommandBarController
        var selectAllToken = -1

        init(model: CommandBarModel, controller: CommandBarController) {
            self.model = model
            self.controller = controller
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            model.query = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                model.moveSelection(-1)
            case #selector(NSResponder.moveDown(_:)):
                model.moveSelection(1)
            case #selector(NSResponder.insertTab(_:)):
                if !model.tab() { model.moveSelection(1) }
            case #selector(NSResponder.deleteBackward(_:)):
                return model.dropCompletion() || model.leaveSite()
            case #selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveToEndOfLine(_:)),
                 #selector(NSResponder.moveToEndOfDocument(_:)):
                return model.acceptCompletion()
            case #selector(NSResponder.insertNewline(_:)):
                model.run()
            case #selector(NSResponder.cancelOperation(_:)):
                if !model.restoreTyped() { controller.hide() }
            default:
                return false
            }
            return true
        }
    }
}
