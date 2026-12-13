import AppKit
import Observation
import SydoraCore
import SydoraIntegrations
import SydoraLocalization

/// An ordered list of sidebar items: a profile's favorites, or a space's
/// pinned or today section.
@MainActor @Observable
final class Container {
    enum Role: String {
        case favorites, pinned, today
    }

    let role: Role
    private(set) var items: [Item] = []

    init(role: Role) {
        self.role = role
    }

    func replace(with items: [Item]) {
        self.items = items
        for item in items {
            item.attach(to: self, parent: nil)
        }
    }

    /// Inserts |item| into |folder| (or at the top level) at |index|.
    func insert(_ item: Item, into folder: Item? = nil, at index: Int? = nil) {
        item.detach()
        if let folder {
            let position = min(index ?? folder.children.count, folder.children.count)
            folder.children.insert(item, at: position)
            item.attach(to: self, parent: folder)
        } else {
            let position = min(index ?? items.count, items.count)
            items.insert(item, at: position)
            item.attach(to: self, parent: nil)
        }
    }

    fileprivate func removeTopLevel(_ item: Item) {
        items.removeAll { $0 === item }
    }

    /// All items, depth first.
    var allItems: [Item] {
        items.flatMap { [$0] + $0.descendants }
    }

    /// All tabs (including tabs inside folders and splits).
    var allTabs: [Item] {
        allItems.filter { $0.kind == .tab }
    }

    func find(id: UUID) -> Item? {
        allItems.first { $0.id == id }
    }
}

/// A sidebar entry: a tab (pinned, favorite or today), a folder, a split
/// view grouping tabs side by side, or an agent chat. A tab is loaded
/// lazily: it gets a Chrome pane the first time it is shown.
@MainActor @Observable
final class Item: Identifiable {
    enum Kind: String, Codable {
        case tab, folder, split, agent
    }

    let id: UUID
    let kind: Kind
    /// A user-chosen name (folders, renamed tabs).
    var customTitle: String?
    /// Folders: an SF Symbol shown inside the folder icon.
    var icon: String?
    /// For pinned tabs and favorites: the URL the tab returns to. For today
    /// tabs: the last known URL.
    var savedURL: String
    var savedTitle: String
    var children: [Item] = []
    var isExpanded = true
    /// Split views: the share of the width (or height) each child gets.
    var splitFractions: [Double] = []
    /// Split views: the tabs one above the other instead of side by side.
    var splitStacked = false
    var lastActiveAt: Date

    private(set) weak var container: Container?
    private(set) weak var parent: Item?

    // Live state while a pane exists.
    var pane: (any OACPage)?
    var liveURL: String?
    var liveTitle: String?
    var favicon: NSImage?
    var isLoading = false
    /// How far the page has loaded, 0–1, while it loads.
    var loadingProgress = 0.0
    var canGoBack = false
    var canGoForward = false
    /// Played sound in the last moments (reported by Chrome).
    var isAudible = false
    var isMuted = false
    /// What the page plays, from Sydora's built-in extension.
    var media: MediaState?
    /// The media card was closed; it comes back when the page plays again.
    var mediaDismissed = false
    /// The page shares the screen, a window or a tab (a video call).
    var screenShare: ScreenShare?
    /// How a page sharing a tab names this one (built-in extension).
    var captureHandle: String?
    /// Chrome's recording indicator: the page uses the camera (video) or
    /// the microphone (audio).
    var mediaAccess = MediaAccess()
    /// The color at the page's edges (PageColor), read when it loads and
    /// when it is shown; the frame takes it while the sidebar is hidden.
    @ObservationIgnored var pageColor: NSColor?
    /// The page's call, as the built-in extension sees it (call.js).
    var call: CallState?
    /// In a call: the page uses the camera or the microphone.
    var isInCall: Bool {
        mediaAccess.video || mediaAccess.audio || call?.camera == true || call?.microphone == true
    }
    /// Its page was closed to save memory; it loads again when shown.
    var isAsleep = false
    /// Sydora: the user asked Sydora to keep this tab's page loaded (a
    /// terminal, an upload, a long generation: work Sydora cannot see).
    /// Until they take it back or quit; not saved (TabProtection).
    var keptAwakeByUser = false
    /// Sydora: it was asleep and its page is loading again; the sidebar keeps
    /// it looking asleep until the page is there (sydora/docs/EXPERIENCE.md).
    var isWaking = false
    /// Sydora: counts the pages this tab's picture could belong to; a
    /// capture of an older one is dropped (TabSnapshots).
    @ObservationIgnored var pictureVisit = 0
    /// When its page was last made (shown, or loaded in the background).
    var loadedAt: Date?
    /// The back/forward history its next page starts with: the one it went
    /// to sleep with, or closed with before it came back from the archive.
    @ObservationIgnored var session: PageSession?
    /// A small picture of the page for the ⌃Tab switcher (memory only).
    var snapshot: NSImage?
    /// Live folders: what fills them, and how the last refresh went.
    var live: LiveSource?
    var liveStatus: LiveStatus?
    /// A pull request in a live folder: its CI checks.
    var checks: Checks?
    /// Agent chats: where Claude Code works and the session it continues.
    var agent: AgentConfig?
    /// Agent chats: the chat itself, from the first time it is shown.
    var agentSession: AgentSession?
    /// Tabs: the chat beside the page (⌘E), until the tab closes.
    var pageChat: PageChat?
    /// Tabs: new and not looked at yet (the morning brief); a dot in the sidebar.
    var isUnread = false

    init(id: UUID = UUID(), kind: Kind, title: String = "", url: String = "", customTitle: String? = nil,
         children: [Item] = [], lastActiveAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.savedTitle = title
        self.savedURL = url
        self.customTitle = customTitle
        self.children = children
        self.lastActiveAt = lastActiveAt
        for child in children {
            child.parent = self
        }
    }

    static func tab(url: String, title: String = "") -> Item {
        Item(kind: .tab, title: title, url: url)
    }

    static func folder(_ name: String, children: [Item] = []) -> Item {
        Item(kind: .folder, customTitle: name, children: children)
    }

    // MARK: Tree

    fileprivate func attach(to container: Container, parent: Item?) {
        self.container = container
        self.parent = parent
        for child in children {
            child.attach(to: container, parent: self)
        }
    }

    /// A live folder's new contents (see LiveFolders).
    func replaceChildren(with items: [Item]) {
        for child in children where !items.contains(where: { $0 === child }) {
            child.parent = nil
            child.container = nil
        }
        children = items
        if let container {
            for child in items {
                child.attach(to: container, parent: self)
            }
        }
    }

    /// Removes the item from its container or parent.
    func detach() {
        if let parent {
            parent.children.removeAll { $0 === self }
            // A split with one tab left is just that tab.
            if parent.kind == .split, parent.children.count == 1, let remaining = parent.children.first,
               let container = parent.container {
                let index = parent.indexInParent
                let grandparent = parent.parent
                parent.detach()
                container.insert(remaining, into: grandparent, at: index)
            }
        } else {
            container?.removeTopLevel(self)
        }
        parent = nil
        container = nil
    }

    var descendants: [Item] {
        children.flatMap { [$0] + $0.descendants }
    }

    var indexInParent: Int {
        if let parent {
            return parent.children.firstIndex { $0 === self } ?? 0
        }
        return container?.items.firstIndex { $0 === self } ?? 0
    }

    func isDescendant(of other: Item) -> Bool {
        var current = parent
        while let item = current {
            if item === other { return true }
            current = item.parent
        }
        return false
    }

    /// The folder this item sits in, if any.
    var parentFolder: Item? {
        parent?.kind == .folder ? parent : nil
    }

    /// The split view this tab is shown in, if any.
    var split: Item? {
        parent?.kind == .split ? parent : nil
    }

    var role: Container.Role? {
        container?.role
    }

    // MARK: Display

    var currentURL: String {
        liveURL ?? savedURL
    }

    /// The German default names of live folders (SidebarView's menus).
    static let liveFolderDefaultNames: Set<String> = ["Meine Pull Requests", "Meine Issues", "Reviews für mich"]

    var displayTitle: String {
        if let customTitle, !customTitle.isEmpty {
            // Sydora: live folders made before their default names were
            // translated keep the German default; it shows translated.
            if live != nil, Self.liveFolderDefaultNames.contains(customTitle) { return L(customTitle) }
            return customTitle
        }
        switch kind {
        case .folder: return "Ordner"
        case .split: return children.map(\.displayTitle).joined(separator: " | ")
        case .agent: return savedTitle.isEmpty ? "Neuer Agent-Chat" : savedTitle
        case .tab:
            if let liveTitle, !liveTitle.isEmpty { return liveTitle }
            if !savedTitle.isEmpty { return savedTitle }
            return URL(string: currentURL)?.host() ?? currentURL
        }
    }

    var host: String {
        URL(string: currentURL)?.host() ?? ""
    }

    /// Whether a pinned tab or favorite moved away from its saved URL.
    var hasNavigatedAway: Bool {
        guard role != .today, let liveURL else { return false }
        func normalized(_ url: String) -> String {
            var text = url.split(separator: "#", maxSplits: 1).first.map(String.init) ?? url
            while text.hasSuffix("/") { text.removeLast() }
            return text
        }
        return normalized(liveURL) != normalized(savedURL)
    }

    // MARK: Persistence

    convenience init(data: ItemData) {
        self.init(id: data.id, kind: data.agent != nil ? .agent : data.kind, title: data.title ?? "", url: data.url ?? "",
                  customTitle: data.customTitle, children: (data.children ?? []).map(Item.init(data:)),
                  lastActiveAt: data.lastActiveAt ?? Date())
        isExpanded = data.isExpanded ?? true
        splitFractions = data.splitFractions ?? []
        splitStacked = data.splitStacked ?? false
        icon = data.icon
        live = data.live
        agent = data.agent
        isUnread = data.unread ?? false
    }

    var data: ItemData {
        var title: String?
        if kind == .tab {
            title = liveTitle ?? savedTitle
        } else if kind == .agent, !savedTitle.isEmpty {
            title = savedTitle
        }
        let hasChildren = kind == .folder || kind == .split
        // An agent chat is saved as a tab with its settings: a build without
        // agent chats then reads a tab, instead of failing on the whole
        // library and starting over with an empty one.
        return ItemData(id: id, kind: kind == .agent ? .tab : kind,
                 title: title,
                 // Sydora: a chat question in the address is not saved.
                 url: kind == .tab ? ServiceRegistry.persistableURL(role == .today ? currentURL : savedURL) : nil,
                 customTitle: customTitle,
                 children: hasChildren ? children.map(\.data) : nil,
                 isExpanded: kind == .folder ? isExpanded : nil,
                 splitFractions: kind == .split && !splitFractions.isEmpty ? splitFractions : nil,
                 splitStacked: kind == .split && splitStacked ? true : nil,
                 lastActiveAt: lastActiveAt,
                 icon: icon,
                 live: kind == .folder ? live : nil,
                 agent: kind == .agent ? agent : nil,
                 unread: kind == .tab && isUnread ? true : nil)
    }
}

// MARK: - Saved form

struct LibraryData: Codable {
    var version = 1
    var profiles: [ProfileData]
    var spaces: [SpaceData]
    var settings: Settings?
    var archive: [ArchivedTab]?
    var selectedSpaceID: UUID?
    /// Windows of their own (tabs dragged out of the sidebar), which come
    /// back at the next launch where they were.
    var separateWindows: [SeparateWindowData]? = nil
}

/// A window of its own for tabs dragged out of the sidebar, as it was saved.
struct SeparateWindowData: Codable {
    /// The space it came from: its profile and theme.
    var homeSpaceID: UUID
    var frame: CGRect
    /// The display it was on (CGDisplay UUID) and that display's frame
    /// then, so it goes back to the same display even after the displays
    /// were rearranged.
    var screenID: String?
    var screenFrame: CGRect?
    var tabs: [ItemData]
    var activeItemID: UUID?
}

struct ProfileData: Codable {
    var id: String
    var name: String
    var favorites: [ItemData]
}

struct SpaceData: Codable {
    var id: UUID
    var name: String
    var icon: String
    /// The theme's first color; all a space had before themes, and still
    /// written for older versions of Sydora.
    var colorHex: String
    var profileID: String
    var pinned: [ItemData]
    var today: [ItemData]
    var activeItemID: UUID?
    /// Colors, intensity, grain and light or dark; nil in libraries from
    /// before themes, whose spaces get their one color as the only handle.
    var theme: ThemeData?
}

struct ItemData: Codable {
    var id: UUID
    var kind: Item.Kind
    var title: String?
    var url: String?
    var customTitle: String?
    var children: [ItemData]?
    var isExpanded: Bool?
    var splitFractions: [Double]?
    var splitStacked: Bool?
    var lastActiveAt: Date?
    var icon: String?
    var live: LiveSource?
    var agent: AgentConfig?
    var unread: Bool?
}

/// What a page shares through getDisplayMedia: "browser" (a tab),
/// "window" or "monitor", and the shared tab's capture handle.
struct ScreenShare: Equatable, Decodable {
    var surface = ""
    var handle = ""
}

struct MediaAccess: Equatable {
    var video = false
    var audio = false
}

/// A page in a call, from the built-in extension's call.js: its live camera
/// and microphone tracks, whether the site has a picture-in-picture of its
/// own (Google Meet), and which floating window shows the call now: "site"
/// (the site's own), "own" (Sydora's), "video" (a video's), or "".
struct CallState: Equatable, Decodable {
    var camera = false
    var microphone = false
    var sitePip = false
    var pip = ""
}

/// A page's audio or video, as its media element and Media Session report it.
struct MediaState: Equatable, Decodable {
    var playing = false
    var video = false
    var audible = false
    var title = ""
    var artist = ""
    var album = ""
    /// The cover: the Media Session's artwork, or a video's poster.
    var artwork = ""
    var pip = false
    /// Where playback was when the page reported it; it moves on from
    /// there at `rate` while playing. 0 when the length is not known.
    var time = 0.0
    var duration = 0.0
    var rate = 1.0
    /// A stream without an end (radio, a live video).
    var live = false
    /// The page has a previous or next track of its own (Media Session).
    var previous = false
    var next = false
    /// When the report arrived (not part of it).
    var reportedAt = Date()

    private enum CodingKeys: String, CodingKey {
        case playing, video, audible, title, artist, album, artwork, pip, time, duration, rate, live, previous, next
    }

    var isSeekable: Bool { duration > 0 && !live }

    /// The position now, moved on from the last report.
    func position(at date: Date) -> Double {
        let moved = playing ? max(0, date.timeIntervalSince(reportedAt)) * rate : 0
        let position = max(0, time + moved)
        return duration > 0 ? min(duration, position) : position
    }
}
