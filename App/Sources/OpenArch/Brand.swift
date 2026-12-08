import Foundation

/// Sydora: the product identity, read from the app's Info.plist (written by
/// App/build.sh from sydora/brand.env). Without those keys every value is
/// OpenArch's own, so an upstream build behaves exactly as before.
/// Keeping identity in one place keeps the diff against OpenArch small.
enum Brand {
    private static func info(_ key: String) -> String? {
        let value = Bundle.main.object(forInfoDictionaryKey: key) as? String
        return (value?.isEmpty ?? true) ? nil : value
    }

    /// The product's name: data folder, keychain item, backups, UI.
    static let name = info("CFBundleName") ?? "OpenArch"
    static let bundleID = Bundle.main.bundleIdentifier ?? "dev.openarch.browser"
    static var isOpenArch: Bool { name == "OpenArch" }
    /// The executable's name (crash reports are named after it).
    static let executable = info("CFBundleExecutable") ?? "OpenArch"
    /// Prefix of the exported drag types (dev.openarch.tab / .space).
    static let typePrefix = isOpenArch ? "dev.openarch" : bundleID
    /// URL scheme for share links.
    static let urlScheme = info("SydoraURLScheme") ?? "openarch"
    /// Source repository, for About, crash reports and the updater.
    static let repository = info("SydoraRepository") ?? "dpfaffenbauer/OpenArch"
    /// Remote feature switches; "off" disables fetching them.
    static let featureSwitchesURL = info("SydoraFeatureSwitchesURL") ?? "https://openarch.app/feature-switches.json"
    /// "external": updates come only from sydora/scripts/update.sh, never
    /// from the app itself.
    static let updates = info("SydoraUpdates") ?? "in-app"
    static var inAppUpdates: Bool { updates == "in-app" }
    /// Notification the Dock plug-in listens to.
    static var dockIconChanged: String { typePrefix + ".dockIconChanged" }
}
