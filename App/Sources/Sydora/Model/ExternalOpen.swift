import Foundation

/// Sydora: a tab Chromium or an extension opens by itself (View Source,
/// chrome.tabs.create, an extension's options page, ...) and the context it
/// belongs to.
///
/// Chromium hands such tabs to the sidebar (OACPane.externalTabHandler).
/// Engines with the context bridge also say which profile opened the tab
/// (OACPane.externalTabContextHandler); older engines give the address only.
struct ExternalOpenRequest: Equatable {
    enum Source: Equatable {
        /// Opened in this Chromium profile (its directory name, Space.profileID).
        case profile(String)
        /// Opened in a private (off-the-record) profile.
        case privateProfile
        /// The engine gave no context (an engine without the bridge).
        case unknown
    }

    let url: String
    let source: Source
}

/// Where an external tab goes. Pure: no UI, no engine; SelfTestIdentity
/// checks every rule.
///
/// Rules (RF-003, contextual isolation):
/// 1. A tab never changes profile. With a known profile it goes to a space
///    of that profile: the current space when it uses it, otherwise the
///    first space that does. No space uses it: refused and the user is told,
///    never opened with another profile's cookies.
/// 2. A private profile's tab never enters the library (it would be saved
///    and reopened with a normal profile).
/// 3. With no context (older engines) it opens in the current space, as
///    before the duplicate fix. During the launch, an address with no context
///    that is already open in another space is left alone: neither a copy
///    with the current space's profile nor a guess at the other space.
/// 4. Reusing an open tab instead of adding one is only for the launch:
///    while the session is restored (and a short grace after), an address
///    already open *in the target space or its profile's favorites* is
///    selected, so a restored Chromium session can't add copies. Later,
///    opening the same address twice is legitimate and adds a tab.
@MainActor
enum ExternalOpenPolicy {
    /// How long after the session is restored an external tab may still be
    /// a restored one. Chromium restores right after a profile's first page
    /// is created, which the launch does for the restored tabs.
    static let restoreGrace: TimeInterval = 20

    enum Decision {
        /// Show this tab that is already open (launch only).
        case select(Item)
        /// Open a new tab in this space.
        case open(in: Space)
        /// Open nothing; |reason| says why.
        case refuse(Reason)
    }

    enum Reason: Equatable {
        /// Launch, no context, and the address is open in another space.
        case restoredElsewhere
        case privateSource
        case noSpaceForProfile(String)
    }

    static func decide(_ request: ExternalOpenRequest, library: Library, current: Space,
                       restoring: Bool) -> Decision {
        let target: Space
        switch request.source {
        case .privateProfile:
            return .refuse(.privateSource)
        case .unknown:
            target = current
        case .profile(let id):
            if current.profileID == id {
                target = current
            } else if let space = library.spaces.first(where: { $0.profileID == id }) {
                target = space
            } else {
                return .refuse(.noSpaceForProfile(id))
            }
        }
        if restoring {
            if let open = openTab(at: request.url, in: target, library: library) {
                return .select(open)
            }
            if request.source == .unknown,
               library.spaces.contains(where: { $0 !== target && openTab(at: request.url, in: $0, library: library) != nil }) {
                return .refuse(.restoredElsewhere)
            }
        }
        return .open(in: target)
    }

    /// A tab at |url| shown with |space|'s profile: its pinned and today
    /// tabs and the favorites of its profile.
    static func openTab(at url: String, in space: Space, library: Library) -> Item? {
        let favorites = library.profiles.first { $0.id == space.profileID }?.favorites.allTabs ?? []
        return (space.pinned.allTabs + space.today.allTabs + favorites).first { $0.currentURL == url }
    }

    /// Whether external tabs may still be restored ones: before the session
    /// is restored, and |restoreGrace| after.
    static func isRestoring(restoredAt: Date?, now: Date = Date()) -> Bool {
        guard let restoredAt else { return true }
        return now.timeIntervalSince(restoredAt) < restoreGrace
    }
}
