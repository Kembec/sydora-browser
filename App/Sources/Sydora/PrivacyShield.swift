import Foundation
import SydoraCore
import SydoraPrivacy

/// Sydora's built-in content blocker: the Sydora Privacy Engine (Brave's
/// adblock-rust, sydora/privacy-ffi) as the engine's request filter
/// (SydoraRequestFilter.h). Every request of every page, frame and worker,
/// in normal and private windows alike, is checked before it reaches the
/// network; a blocked one fails as ERR_BLOCKED_BY_CLIENT. Nothing leaves the
/// Mac: the lists ship with the app (sydora/privacy-lists.json) and the
/// counters stay in memory.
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

    /// Registers the filter with the engine and loads the lists off the
    /// main thread. Call once, before OACEngine.runMessageLoop().
    @MainActor
    static func start() {
        guard engineFilters else {
            print("[Sydora] content blocker: this engine has no request filter yet; nothing is blocked")
            return
        }
        OACEngine.setRequestFilter(sydora_privacy_filter)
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
