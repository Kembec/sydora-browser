import SydoraCore

/// The content blocker for one page: whether it can work there, and the
/// list of sites it leaves alone. Pure, so the self-test covers it.
enum SiteBlocking {
    enum Availability: Equatable {
        case available
        /// Safari's engine has no request filter of ours.
        case webKitPage
        case unsupportedEngine
        case noLists
        case turnedOff
    }

    static func availability(state: PrivacyShield.State, isWebKit: Bool) -> Availability {
        if isWebKit { return .webKitPage }
        switch state {
        case .unsupportedEngine: return .unsupportedEngine
        case .noLists: return .noLists
        case .off: return .turnedOff
        case .protected: return .available
        }
    }

    /// |sites| with blocking on or off for the site of |url|. On removes
    /// every entry that covers it: "example.com" also covers its subdomains.
    static func exceptions(_ sites: [String], blocking on: Bool, url: String) -> [String] {
        guard let host = KeepAwakeSites.host(of: url) else { return sites }
        if on { return sites.filter { !KeepAwakeSites.listed(url, in: [$0]) } }
        return KeepAwakeSites.listed(url, in: sites) ? sites : sites + [host]
    }
}
