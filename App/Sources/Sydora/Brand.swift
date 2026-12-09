import Foundation

/// The product identity, read from the app's Info.plist (written by
/// App/build.sh from sydora/identity.env and sydora/brand.env). The
/// fallbacks are the public defaults, for a build without those keys.
enum Brand {
    private static func info(_ key: String) -> String? {
        let value = Bundle.main.object(forInfoDictionaryKey: key) as? String
        return (value?.isEmpty ?? true) ? nil : value
    }

    /// The product's name: data folder, keychain item, backups, UI.
    static let name = info("CFBundleName") ?? "Sydora"
    static let bundleID = Bundle.main.bundleIdentifier ?? "dev.sydora.kembec.community"
    /// The executable's name (crash reports are named after it).
    static let executable = info("CFBundleExecutable") ?? "Sydora"
    /// Prefix of the exported drag types (<bundle id>.tab / .space).
    static let typePrefix = bundleID
    /// URL scheme for share links.
    static let urlScheme = info("SydoraURLScheme") ?? "sydora"
    /// Source repository, for About, crash reports and the updater.
    static let repository = info("SydoraRepository") ?? "Kembec/sydora-browser"
    /// Remote feature switches; "off" disables fetching them.
    static let featureSwitchesURL = info("SydoraFeatureSwitchesURL") ?? "https://sydora.kembec.com/feature-switches.json"
    /// "external": updates come only from sydora/scripts/update.sh, never
    /// from the app itself.
    static let updates = info("SydoraUpdates") ?? "in-app"
    static var inAppUpdates: Bool { updates == "in-app" }
    /// Apple team whose Developer ID must sign an in-app update (TEAM_ID in
    /// sydora/identity.env); empty: no update is accepted.
    static let teamID = info("SydoraTeamID") ?? ""
    /// Notification the Dock plug-in listens to.
    static var dockIconChanged: String { typePrefix + ".dockIconChanged" }
}
