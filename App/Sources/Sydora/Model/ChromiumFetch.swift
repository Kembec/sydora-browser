import Foundation
import SydoraCore

/// Downloads made by Sydora's own UI, through Chromium's network stack
/// (URLSession loses its connections in a process that runs Chromium).
///
/// Every call names the identity it uses; there is no default profile, so a
/// request can never pick up a profile's cookies by accident
/// (sydora/docs/PRIVACY-CONSTITUTION.md, PRIV-NET-1):
///
/// - `publicResource`: icons, covers, opt-in search suggestions. No cookies
///   of any profile, https only, bounded. It runs in a private, in-memory
///   context of its own that never holds a login.
/// - `authenticated(_:as:)`: with one profile's cookies, for an integration
///   the user turned on in that profile (Live Folders, the explicit Google
///   account check). Callers are registered in sydora/security/egress.json.
@MainActor
enum ChromiumFetch {
    /// The largest public answer Sydora's UI reads (an icon, a cover, a
    /// suggestion list).
    static let publicLimit = 2 * 1024 * 1024

    /// A private profile that only ever fetches public resources: in memory,
    /// no login, never shown. Made on the first public fetch.
    private static var anonymous: OACProfile?

    static func publicResource(_ url: URL, headers: [String: String] = [:]) async -> (Data?, Int) {
        // https only; plain http just for the self-test's local server.
        guard url.scheme == "https" || (AppPaths.isSelfTest && url.host() == "127.0.0.1") else { return (nil, 0) }
        let profile = anonymous ?? OACProfile.makePrivate()
        anonymous = profile
        let selector = #selector(OACProfile.fetchPublicURL(_:headers:maxBytes:completion:))
        let engineOmitsCredentials = profile.responds(to: selector)
        let (data, status) = await bounded { finish in
            if engineOmitsCredentials {
                // Engines with Sydora's public fetch: no cookies, no cache, capped.
                profile.fetchPublicURL(url.absoluteString, headers: headers, maxBytes: publicLimit) { finish($0, $1) }
            } else {
                // Older engines: the private context above has no login and
                // keeps nothing on disk; the size cap is applied after.
                profile.fetchURL(url.absoluteString, headers: headers) { finish($0, $1) }
            }
        }
        guard let data, data.count <= publicLimit else { return (nil, data == nil ? status : 0) }
        return (data, status)
    }

    static func authenticated(_ url: URL, as profile: OACProfile, headers: [String: String] = [:]) async -> (Data?, Int) {
        // https only; plain http just for the self-test's local server.
        guard url.scheme == "https" || (AppPaths.isSelfTest && url.host() == "127.0.0.1") else { return (nil, 0) }
        // Engines with the site fetch send the site's own SameSite=Lax and
        // Strict cookies, as when the user opens the address (GitHub's login
        // is Lax: without them a Live Folder looks signed out). Older
        // engines send only SameSite=None cookies.
        let siteFetch = profile.fetchesAsSite
        return await bounded { finish in
            if siteFetch {
                profile.fetchSiteURL(url.absoluteString, headers: headers) { finish($0, $1) }
            } else {
                profile.fetchURL(url.absoluteString, headers: headers) { finish($0, $1) }
            }
        }
    }

    /// No fetch waits forever, on any engine: after |timeout| the caller gets
    /// (nil, 0) and a late answer is dropped.
    static let timeout: Double = 30

    private static func bounded(_ start: (@escaping (Data?, Int) -> Void) -> Void) async -> (Data?, Int) {
        await withCheckedContinuation { continuation in
            // The engine may answer on any thread: resume exactly once.
            let once = NSLock()
            nonisolated(unsafe) var done = false
            let finish: @Sendable (Data?, Int) -> Void = { data, status in
                once.lock()
                let first = !done
                done = true
                once.unlock()
                if first { continuation.resume(returning: (data, status)) }
            }
            start(finish)
            after(timeout) { finish(nil, 0) }
        }
    }
}

extension OACProfile {
    /// Whether this engine's credentialed fetch can belong to the requested
    /// site (fetchSiteURL): its SameSite=Lax and Strict cookies go along.
    var fetchesAsSite: Bool { responds(to: #selector(OACProfile.fetchSiteURL(_:headers:completion:))) }
}
