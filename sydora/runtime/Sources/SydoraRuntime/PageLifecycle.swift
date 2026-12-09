import Foundation

/// Where a page's resources are. A tab exists (it is registered in the
/// library) whatever its residency; only `active`, `warm` and `frozen` pages
/// hold a renderer.
public enum PageResidency: String, Sendable, Codable, CaseIterable {
    /// On screen, or needed for work right now.
    case active
    /// Loaded in the background and running, inside the budget.
    case warm
    /// Loaded, with its script execution suspended by the engine (Chromium's
    /// page lifecycle "frozen" state). DOM, JS heap and form contents stay in
    /// memory; timers, network callbacks and workers of the page are paused.
    case frozen
    /// Its renderer was released. What comes back is the back/forward
    /// history and the address (PageSession), not the page's live state:
    /// the page loads again when it is shown.
    case hibernated
    /// Never loaded in this run: metadata only (address, title, favicon).
    case cold

    /// Whether the page holds a renderer.
    public var isResident: Bool { self == .active || self == .warm || self == .frozen }
}

/// Why a page must keep its renderer (and keep running) right now. A
/// protection is independent of residency: a frozen page that gains one is
/// thawed, a hibernated page that gains one stays hibernated until shown.
public enum Protection: String, Sendable, Codable, CaseIterable, Comparable {
    /// Shown in a window.
    case visible
    /// Played sound in the last moments.
    case audible
    /// Media playing (or in picture-in-picture).
    case media
    /// Camera or microphone in use, or a call the built-in extension sees.
    case call
    /// Sharing the screen, a window or a tab.
    case screenShare
    /// A pinned chat, mail or calendar site the user keeps awake (Settings).
    case keepAwakeSite
    /// A lease is held on the page (an agent working on it, open DevTools, a
    /// test): see LeaseRegistry.
    case lease
    /// Still loading.
    case loading
    /// The page has work that would be lost: it asks before leaving, or a
    /// field holds text that differs from what the page loaded with. Found
    /// by probing the page just before acting, not part of the snapshot.
    case unsavedWork

    public static func < (lhs: Protection, rhs: Protection) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// What the governor knows about one tab's page at one moment. Built by the
/// app from its tabs; the policy never sees pages or windows.
public struct PageSnapshot: Sendable, Equatable {
    public var id: UUID
    public var residency: PageResidency
    public var protections: Set<Protection>
    /// Last time the user showed the tab.
    public var lastActiveAt: Date
    /// Last time its page was made (shown, or loaded in the background).
    public var loadedAt: Date?
    /// Last time it woke from hibernation; a page that just woke is not
    /// hibernated again for a while (wakeCooldown), except under critical
    /// pressure.
    public var lastWokeAt: Date?
    /// How often the user showed it within the frequency window.
    public var recentActivations: Int
    /// Its engine can freeze it (Chromium); WebKit pages cannot.
    public var canFreeze: Bool
    /// It belongs to a space some window shows right now.
    public var inShownSpace: Bool
    /// A pinned tab or favorite: the user comes back to it.
    public var isPinned: Bool

    public init(id: UUID, residency: PageResidency, protections: Set<Protection> = [], lastActiveAt: Date,
                loadedAt: Date? = nil, lastWokeAt: Date? = nil, recentActivations: Int = 0, canFreeze: Bool = true,
                inShownSpace: Bool = false, isPinned: Bool = false) {
        self.id = id
        self.residency = residency
        self.protections = protections
        self.lastActiveAt = lastActiveAt
        self.loadedAt = loadedAt
        self.lastWokeAt = lastWokeAt
        self.recentActivations = recentActivations
        self.canFreeze = canFreeze
        self.inShownSpace = inShownSpace
        self.isPinned = isPinned
    }

    /// The moment the page was last of use: shown, or loaded in the
    /// background (a tab loaded a moment ago counts as recent too).
    public var lastUsedAt: Date { max(lastActiveAt, loadedAt ?? .distantPast) }
}

/// How many tabs are in each state: what Sydora Pulse and the benchmark
/// report. `registered` counts every tab; the others count pages.
public struct ResidencyCounts: Sendable, Equatable, CustomStringConvertible {
    public var registered = 0
    public var active = 0
    public var warm = 0
    public var frozen = 0
    public var hibernated = 0
    public var cold = 0
    public var protected = 0

    public init() {}

    public init(_ pages: [PageSnapshot]) {
        for page in pages { add(page) }
    }

    public mutating func add(_ page: PageSnapshot) {
        registered += 1
        switch page.residency {
        case .active: active += 1
        case .warm: warm += 1
        case .frozen: frozen += 1
        case .hibernated: hibernated += 1
        case .cold: cold += 1
        }
        if !page.protections.subtracting([.visible]).isEmpty { protected += 1 }
    }

    public var resident: Int { active + warm + frozen }

    public var description: String {
        "registered=\(registered) resident=\(resident) active=\(active) warm=\(warm) frozen=\(frozen) "
            + "hibernated=\(hibernated) cold=\(cold) protected=\(protected)"
    }
}
