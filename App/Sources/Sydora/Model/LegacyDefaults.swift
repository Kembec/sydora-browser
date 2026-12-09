import Foundation

/// Preferences saved under an earlier bundle id (SydoraLegacyBundleIDs,
/// LEGACY_BUNDLE_IDS in sydora/identity.env) move to the current one on its
/// first launch: macOS keeps them per bundle id, so a new id would otherwise
/// start without them. Runs before anything reads UserDefaults.
enum LegacyDefaults {
    static func migrate(
        defaults: UserDefaults = .standard,
        current: String? = Bundle.main.bundleIdentifier,
        legacy: String? = Bundle.main.object(forInfoDictionaryKey: "SydoraLegacyBundleIDs") as? String
    ) {
        guard let current, defaults.persistentDomain(forName: current)?.isEmpty ?? true else { return }
        for id in (legacy ?? "").split(separator: " ").map(String.init) where id != current {
            if let saved = defaults.persistentDomain(forName: id), !saved.isEmpty {
                defaults.setPersistentDomain(saved, forName: current)
                return
            }
        }
    }
}
