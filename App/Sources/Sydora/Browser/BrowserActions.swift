import AppKit
import SydoraCore
import SydoraLocalization
import UniformTypeIdentifiers

/// Sidebar actions: drag and drop, spaces, tidying up.
extension BrowserWindowController {
    /// Handles a drop of a sidebar item (its id as text) or a link: from a
    /// page, another app, or a file from Finder.
    @discardableResult
    func handleDrop(_ providers: [NSItemProvider], target: DropTarget) -> Bool {
        loadDroppedString(providers) { string in
            // Several selected rows, one id per line.
            let ids = string.split(separator: "\n").compactMap { UUID(uuidString: String($0)) }
            if ids.count > 1 {
                return self.moveAll(ids.compactMap { self.ownItem(id: $0) }, to: target)
            }
            if let id = UUID(uuidString: string), let item = self.ownItem(id: id) {
                self.move(item, to: target)
            } else if let id = UUID(uuidString: string), let (item, owner) = self.foreignItem(id: id) {
                if self.isSeparate {
                    // From the main window or another separate window: in here.
                    self.takeIn(item, from: owner, at: target)
                } else {
                    // Back from a separate window: into this space, and shown here.
                    owner.moveToSpace(item, self.state.space)
                    self.move(item, to: target)
                    self.select(item)
                }
            } else if let url = Self.droppedLink(string) {
                let item = Item.tab(url: url)
                self.state.space.today.insert(item, at: 0)
                self.move(item, to: target)
                self.select(item)
            }
        }
    }

    @discardableResult
    func handleDrop(_ providers: [NSItemProvider], toSpace space: Space) -> Bool {
        loadDroppedString(providers) { self.drop($0, toSpace: space) }
    }

    /// A tab dropped on a space's icon moves there; a link opens there.
    func drop(_ string: String, toSpace space: Space) {
        let ids = string.split(separator: "\n").compactMap { UUID(uuidString: String($0)) }
        if ids.count > 1 {
            for item in ids.compactMap({ ownItem(id: $0) }) { moveToSpace(item, space) }
            return clearSelection()
        }
        if let id = UUID(uuidString: string), let item = ownItem(id: id) {
            moveToSpace(item, space)
        } else if !isStandalone, let id = UUID(uuidString: string), let (item, owner) = foreignItem(id: id) {
            owner.moveToSpace(item, space)
            select(item)
        } else if let url = Self.droppedLink(string) {
            switchSpace(to: space)
            openInNewTab(url)
        }
    }

    /// A dragged sidebar item of this window: the library's, or a private or
    /// separate window's own (they take no others).
    func ownItem(id: UUID) -> Item? {
        isStandalone ? state.space.today.find(id: id) : library.item(id: id)
    }

    /// A tab dragged in from another window, and the window it comes from:
    /// a library window takes a separate window's tabs, a separate window
    /// also the library's and those of other separate windows. Private
    /// windows take none.
    func foreignItem(id: UUID) -> (Item, BrowserWindowController)? {
        guard !isPrivate, let app = NSApp.delegate as? AppDelegate else { return nil }
        for browser in app.browsers where browser !== self && browser.isSeparate {
            if let item = browser.state.space.today.find(id: id) { return (item, browser) }
        }
        guard isSeparate, let item = library.item(id: id) else { return nil }
        // The library window showing it, else the main window.
        if let owner = item.pane?.delegate as? BrowserWindowController, !owner.isStandalone {
            return (item, owner)
        }
        return app.mainBrowser.map { (item, $0) }
    }

    /// A separate window takes |item| from |owner| and shows it, at |target|
    /// in its sidebar (else on top). A tab under the line moves here with its
    /// page, like dragging it out of the sidebar; a pinned tab or favorite
    /// stays and opens a copy here.
    func takeIn(_ item: Item, from owner: BrowserWindowController, at target: DropTarget? = nil) {
        guard isSeparate, let homeSpace, item.kind == .tab else { return }
        if item.role == .pinned || item.role == .favorites {
            let copy = openInNewTab(item.currentURL, select: false)
            if let target { move(copy, to: target) }
            select(copy)
            return
        }
        let wasActive = owner.state.activeItem === item
        let next = wasActive ? owner.neighbor(forClosing: item) : nil
        if library.profile(for: item, in: owner.state.space).id != homeSpace.profileID {
            // Another profile: the page loads again, with this one's cookies.
            item.savedURL = item.currentURL
            unload(item)
        }
        if let target {
            // At the end first, so the place it moves to stays where it was.
            state.space.today.insert(item)
            move(item, to: target)
        } else {
            state.space.today.insert(item, at: 0)
        }
        // Its page moves over as it is (see claim).
        select(item)
        if wasActive {
            if let next { owner.select(next) } else { owner.showNothing() }
        } else {
            owner.layoutContent()
        }
        library.setNeedsSave()
    }

    /// A tab dropped on another Sydora window's page rather than its
    /// sidebar (the page does not take tabs itself): it moves there, as if
    /// dropped on top of that window's tabs.
    func takeDroppedOnPage(_ item: Item) {
        guard let (item, owner) = foreignItem(id: item.id) else { return }
        if isSeparate {
            takeIn(item, from: owner)
        } else {
            owner.moveToSpace(item, state.space)
            select(item)
        }
    }

    /// A dropped string worth a tab: a web or file address, or one without
    /// its scheme ("example.com/page"). Other text is not.
    static func droppedLink(_ string: String) -> String? {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https", "file"].contains(scheme) {
            return text
        }
        guard !text.isEmpty, !text.contains(where: \.isWhitespace), let url = URL(string: "https://" + text),
              url.host()?.contains(".") == true else { return nil }
        return url.absoluteString
    }

    private func loadDroppedString(_ providers: [NSItemProvider], _ handler: @escaping @MainActor (String) -> Void) -> Bool {
        let wrapped: @MainActor (String) -> Void = { string in
            // A sidebar item landed in a window: no separate window for it.
            if string.split(separator: "\n").first.flatMap({ UUID(uuidString: String($0)) }) != nil {
                BrowserWindowController.tabDropHandled = true
            }
            handler(string)
        }
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.sydoraTab.identifier) }) {
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.sydoraTab.identifier) { data, _ in
                guard let string = data.flatMap({ String(data: $0, encoding: .utf8) }) else { return }
                Task { @MainActor in wrapped(string) }
            }
            BrowserWindowController.tabDropHandled = true
            return true
        }
        // Links from pages, Safari, Mail and files from Finder come as URLs,
        // often without any text.
        if let provider = providers.first(where: { $0.canLoadObject(ofClass: NSURL.self) }) {
            _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
                guard let string = (object as? NSURL)?.absoluteString else { return }
                Task { @MainActor in wrapped(string) }
            }
            return true
        }
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let string = (object as? NSString).map(String.init) else { return }
            Task { @MainActor in wrapped(string) }
        }
        return true
    }

    /// Takes over a pane that lives elsewhere (Little Sydora) as a new
    /// today tab, without reloading the page.
    func adopt(_ pane: any OACPage, into space: Space, url: String, title: String, favicon: NSImage?) {
        let item = Item.tab(url: url, title: title)
        item.pane = pane
        item.liveURL = url
        item.liveTitle = title
        item.favicon = favicon
        pane.delegate = self
        pane.cornerRadius = 8
        pane.activatesOnShow = AppPaths.panesActivate
        pane.toolbarVisible = library.settings.showChromeToolbar
        registerPane(pane, for: item)
        space.today.insert(item, at: 0)
        select(item)
        library.setNeedsSave()
    }

    /// A separate window that comes back gets its tabs again, top to bottom.
    func adoptArchived(_ tabs: [ArchivedTab]) {
        let items = tabs.map(item(for:))
        for (index, item) in items.enumerated() {
            state.space.today.insert(item, at: index)
        }
        if let first = items.first { select(first) }
    }

    /// The tab an archive entry comes back as, with the back/forward history
    /// it closed with.
    private func item(for archived: ArchivedTab) -> Item {
        let item = Item.tab(url: archived.url, title: archived.title)
        item.session = ClosedTabSessions.take(archived.sessionID)
        return item
    }

    func restoreArchived(_ tab: ArchivedTab) {
        library.removeArchived(tab)
        restore(tab)
    }

    /// An archived tab comes back where it was: in its space, at its place
    /// under the line.
    func restore(_ archived: ArchivedTab) {
        let item = item(for: archived)
        let space = isStandalone ? state.space : (library.space(id: archived.spaceID) ?? state.space)
        space.today.insert(item, at: min(archived.index ?? 0, space.today.items.count))
        select(item)
        library.setNeedsSave()
    }

    func moveToSpace(_ item: Item, _ space: Space) {
        guard space !== state.space || item.role == .favorites else { return }
        let anchor = item.split ?? item
        let tabs = anchor.kind == .tab ? [anchor] : anchor.descendants.filter { $0.kind == .tab }
        let sameProfile = space.profileID == library.profile(for: item, in: state.space).id
        let wasShown = tabs.contains { $0 === state.activeItem } || anchor === state.activeItem
        for tab in tabs where !sameProfile {
            tab.savedURL = tab.currentURL
            unload(tab)
        }
        if anchor.role == .pinned || anchor.kind == .folder {
            space.pinned.insert(anchor)
        } else {
            space.today.insert(anchor, at: 0)
        }
        if wasShown {
            for tab in tabs { tab.pane?.hide() }
            if let next = orderedTabs.filter({ $0.pane != nil }).max(by: { $0.lastActiveAt < $1.lastActiveAt }) {
                select(next)
            } else {
                state.activeItem = nil
                layoutContent()
            }
        }
        library.setNeedsSave()
    }

    /// From a separate window: |item| goes to |space| and shows there, in
    /// the main window.
    func moveBack(_ item: Item, to space: Space) {
        guard isSeparate, let main = (NSApp.delegate as? AppDelegate)?.mainBrowser else { return }
        let anchor = item.split ?? item
        moveToSpace(anchor, space)
        main.showWindow(nil)
        main.select(anchor)
    }

    func deletePinned(_ item: Item) {
        let anchor = item.split ?? item
        for tab in anchor.kind == .tab ? [anchor] : anchor.descendants where tab.kind == .tab {
            library.archive(tab)
            if state.activeItem === tab { close(tab) }
            unload(tab)
        }
        anchor.detach()
        layoutContent()
        library.setNeedsSave()
    }

    /// Archives every today tab of the current space ("Aufräumen"). Agent
    /// chats stay: there is no archive to bring them back from.
    func clearToday() {
        let tabs = state.space.today.allTabs
        let activeWasToday = tabs.contains { $0 === state.activeItem }
        for tab in tabs {
            if !isPrivate { library.archive(tab, from: homeSpace) }
            discardPageChat(tab)
            unload(tab)
        }
        for item in state.space.today.items where item.kind != .agent {
            item.detach()
        }
        if activeWasToday {
            state.activeItem = nil
            state.space.activeItemID = nil
        }
        layoutContent()
        library.setNeedsSave()
    }

    func addSpace() {
        let used = Set(library.spaces.map(\.colorHex))
        let color = spaceColorPresets.first { !used.contains($0) } ?? spaceColorPresets[library.spaces.count % spaceColorPresets.count]
        // Sydora: every space has a profile of its own (extensions, logins).
        let space = library.addSpaceWithOwnProfile(name: L("Neuer Space"), icon: "star.fill", colorHex: color)
        switchSpace(to: space)
        state.editingSpaceID = space.id
    }

    func deleteSpace(_ space: Space) {
        guard library.spaces.count > 1 else { return }
        guard deleteSpaceAlert(space).runModal() == .alertFirstButtonReturn else { return }
        removeSpace(space)
    }

    /// The question before deleting |space|. "Löschen" is marked destructive,
    /// so it has no Return key and Escape cancels (INTERACTION.md; checked
    /// with real keys by --interaction-test).
    func deleteSpaceAlert(_ space: Space) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L("Space „%@“ löschen?", space.name)
        alert.informativeText = deleteSpaceMessage(space)
        alert.addButton(withTitle: L("Löschen"))
        alert.addButton(withTitle: L("Abbrechen"))
        alert.buttons[0].hasDestructiveAction = true
        return alert
    }

    /// What deleting |space| does to its tabs, for the question before.
    func deleteSpaceMessage(_ space: Space) -> String {
        let pinned = space.pinned.allTabs.count, open = space.today.allTabs.count
        let folders = space.pinned.allItems.filter { $0.kind == .folder }.count
        let chats = (space.pinned.allItems + space.today.allItems).filter { $0.kind == .agent }.count
        func tabs(_ count: Int) -> String { Localization.count(count, one: "1 Tab", other: "%lld Tabs") }
        var parts: [String] = []
        if pinned + open == 0 {
            parts.append(L("Der Space hat keine Tabs."))
        } else {
            var what: [String] = []
            if pinned > 0 {
                let folderText = folders == 1 ? L("1 Ordner") : L("%lld Ordnern", folders)
                what.append(folders > 0 ? L("%@ angeheftet (in %@)", tabs(pinned), folderText)
                                        : L("%@ angeheftet", tabs(pinned)))
            }
            if open > 0 { what.append(L("%@ offen", tabs(open))) }
            parts.append(L("%@: sie kommen ins Archiv (Bibliothek › Archiv, ⇧⌘T), von wo du sie wieder öffnen kannst. Die Ordner gehen verloren.",
                           what.joined(separator: L(", "))))
        }
        if chats > 0 {
            parts.append(Localization.count(chats, one: "1 Agent-Chat wird gelöscht.",
                                            other: "%lld Agent-Chats werden gelöscht."))
        }
        let profile = library.profile(id: space.profileID).name
        parts.append(L("Das Profil „%@“ mit seinen Logins und Cookies bleibt.", profile))
        return parts.joined(separator: " ")
    }

    /// Deletes |space| without asking; its tabs go into the archive.
    func removeSpace(_ space: Space) {
        guard library.spaces.count > 1 else { return }
        if space === state.space, let other = library.spaces.first(where: { $0 !== space }) {
            switchSpace(to: other)
        }
        // Pinned first, so that ⇧⌘T brings back the open tabs first.
        for tab in space.pinned.allTabs + space.today.allTabs {
            library.archive(tab)
            unload(tab)
        }
        library.removeSpace(space)
        layoutContent()
    }

    /// Moves a space to another profile. Its open tabs reload in the new one.
    func setProfile(_ profileID: String, for space: Space) {
        guard space.profileID != profileID else { return }
        for tab in space.pinned.allTabs + space.today.allTabs {
            tab.savedURL = tab.role == .today ? tab.currentURL : tab.savedURL
            unload(tab)
        }
        space.profileID = profileID
        // Sydora: its live folders refresh with the new profile's session.
        LiveFolders.shared.visibilityChanged()
        if space === state.space {
            if let active = state.activeItem, library.space(containing: active) === space || active.role == .favorites {
                state.activeItem = nil
                select(active)
            } else {
                layoutContent()
            }
        }
        library.setNeedsSave()
    }
}

/// Importing.
extension BrowserWindowController {
    /// Closes every pane before the library's contents are replaced.
    func prepareForLibraryReplacement() {
        for container in library.allContainers {
            for tab in container.allTabs {
                unload(tab)
            }
            // An import replaces the sidebar: its agent chats go with it.
            for item in container.allItems where item.kind == .agent {
                item.agentSession?.discard()
                AgentSession.deleteTranscript(item.id)
            }
        }
        state.activeItem = nil
        layoutContent()
    }

    func libraryWasReplaced() {
        let space = library.space(id: library.selectedSpaceID) ?? library.spaces[0]
        state.space = space
        library.selectedSpaceID = space.id
        // Sydora: an imported library's live folders start (or stop) at once.
        LiveFolders.shared.visibilityChanged()
        if let id = space.activeItemID, let item = library.item(id: id) {
            select(item)
        } else {
            layoutContent()
        }
    }

    /// A pinned folder with a Web Store link per Arc extension.
    func addExtensionFolder(_ extensions: [ArcExtensions.Extension]) {
        let folder = Item.folder("Extensions aus Arc",
                                 children: extensions.map { Item.tab(url: $0.storeURL, title: $0.name) })
        state.space.pinned.insert(folder, at: 0)
        library.setNeedsSave()
        if let first = folder.children.first {
            select(first)
        }
    }
}
