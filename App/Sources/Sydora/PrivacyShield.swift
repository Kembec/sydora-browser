import Foundation
import SydoraCore
import SydoraPrivacy

/// Sydora's built-in content blocker: the Sydora Privacy Engine (Brave's
/// adblock-rust, sydora/privacy-ffi) as the engine's request filter
/// (SydoraRequestFilter.h). Every request of every page, frame and worker,
/// in normal and private windows alike, is checked before it reaches the
/// network; a blocked one fails as ERR_BLOCKED_BY_CLIENT. The cosmetic filter
/// (SydoraCosmeticFilter.h) hides what a blocked ad leaves behind. Nothing
/// leaves the Mac: the lists ship with the app (sydora/privacy-lists.json)
/// and the counters stay in memory. Pages in Safari's engine aren't covered.
///
/// Without lists (none pinned yet, or none that verify) nothing is blocked
/// and `state` says so; it never pretends to protect.
enum PrivacyShield {
    enum State: Equatable {
        /// The engine predates the request filter (OACEngine has no
        /// setRequestFilter:).
        case unsupportedEngine
        case noLists
        case protected(lists: Int)
        case off
    }

    /// The compiled lists between launches; rebuilt when stale or damaged.
    private static var cacheURL: URL {
        AppPaths.support.appendingPathComponent("PrivacyEngine.cache")
    }

    private static var listsManifest: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("PrivacyLists/lists.json")
    }

    /// Whether this engine takes a request filter (engines built before
    /// request_filter.mm don't).
    @MainActor
    private static var engineFilters: Bool {
        (OACEngine.self as AnyObject).responds(to: #selector(OACEngine.setRequestFilter(_:)))
    }

    /// Exceptions made in private windows: never saved, gone with the last one.
    @MainActor private static var privateExceptions: [String] = []

    /// Registers the filter with the engine and loads the lists off the
    /// main thread. Call once, before OACEngine.runMessageLoop().
    @MainActor
    static func start() {
        guard engineFilters else {
            print("[Sydora] content blocker: this engine has no request filter yet; nothing is blocked")
            return
        }
        OACEngine.setRequestFilter(sydora_privacy_filter)
        if (OACEngine.self as AnyObject).responds(to: #selector(OACEngine.setCosmeticFilter(_:))) {
            OACEngine.setCosmeticFilter(sydora_privacy_cosmetic_filter())
        }
        guard let manifest = listsManifest, FileManager.default.fileExists(atPath: manifest.path) else {
            print("[Sydora] content blocker: no filter lists in this build; nothing is blocked")
            return
        }
        let cache = cacheURL.path
        DispatchQueue.global(qos: .userInitiated).async {
            let started = Date()
            let result = sydora_privacy_load(manifest.path, cache)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if Int(result) == Int(kSydoraPrivacyLoadOK) {
                let stats = currentStats()
                print("[Sydora] content blocker: \(stats.list_count) lists in \(ms) ms\(stats.compiled_from_cache != 0 ? " (cached)" : "")")
            } else {
                print("[Sydora] content blocker: lists refused (\(result)); nothing is blocked")
            }
        }
    }

    /// The user's settings (Settings.applyToChromium); they hold whether the
    /// lists are loaded yet or not.
    @MainActor
    static func apply(isEnabled: Bool, exceptions: [String]) {
        sydora_privacy_set_enabled(isEnabled ? 1 : 0)
        let hosts = (exceptions + privateExceptions).compactMap(KeepAwakeSites.normalize)
        _ = sydora_privacy_set_site_exceptions(hosts.joined(separator: "\n"))
    }

    @MainActor
    static func isExcepted(_ url: String, saved: [String]) -> Bool {
        KeepAwakeSites.listed(url, in: saved + privateExceptions)
    }

    /// Turns blocking on or off for the site of |url| and returns the
    /// exceptions to save. Turned off in a private window, the site stays
    /// out of them. `apply` makes the change count.
    @MainActor
    static func setBlocking(_ on: Bool, on url: String, saved: [String], isPrivate: Bool) -> [String] {
        if on || isPrivate {
            privateExceptions = SiteBlocking.exceptions(privateExceptions, blocking: on, url: url)
        }
        return on || !isPrivate ? SiteBlocking.exceptions(saved, blocking: on, url: url) : saved
    }

    /// The last private window closed: nothing of it stays in memory.
    @MainActor
    static func forgetPrivateBrowsing() {
        privateExceptions = []
        sydora_privacy_clear_site_counts(1)
    }

    /// Requests blocked on the pages of |url|'s host since the launch.
    static func blockedCount(on url: String, isPrivate: Bool) -> Int {
        guard let host = URLComponents(string: url)?.host else { return 0 }
        return Int(clamping: sydora_privacy_site_blocked(host, isPrivate ? 1 : 0))
    }

    static func currentStats() -> SydoraPrivacyStats {
        var stats = SydoraPrivacyStats()
        _ = sydora_privacy_stats(&stats)
        return stats
    }

    @MainActor
    static var state: State {
        guard engineFilters else { return .unsupportedEngine }
        let stats = currentStats()
        switch stats.state {
        case Int32(kSydoraPrivacyProtected): return .protected(lists: Int(stats.list_count))
        case Int32(kSydoraPrivacyOff): return .off
        default: return .noLists
        }
    }
}
