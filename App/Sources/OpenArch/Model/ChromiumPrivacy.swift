import OpenArchCore

/// Chromium services that Sydora does not use and that would otherwise talk
/// to Google on their own, with the profile's cookies, as soon as a profile
/// loads. Each is a documented Chromium preference (the same switch a
/// person or an administrator can set), never an undocumented flag, and
/// none is a security protection: Safe Browsing, certificate checks,
/// revocation lists and component updates are left alone.
/// sydora/docs/PRIVACY-CONSTITUTION.md (PRIV-CHR-1) keeps the reasons and
/// the privacy gate's net log proves the effect; sydora/tools/privacy_check.py
/// fails if one disappears.
@MainActor
enum ChromiumPrivacy {
    struct Preference {
        let name: String
        let value: Any
        /// What would otherwise leave the browser.
        let reason: String
    }

    static let preferences: [Preference] = [
        // Sydora has no browser-level Google sign-in or sync: Google accounts
        // live in the web pages of a profile, where signing in keeps working
        // (as with Chrome's "Allow Chrome sign-in" off). Measured: this alone
        // does not stop Chromium's ListAccounts at start (main.swift does).
        Preference(name: "signin.allowed", value: false,
                   reason: "browser-level Google sign-in (DICE), account reconciliation and sync"),
        // Chromium copies this into signin.allowed when a profile starts.
        Preference(name: "signin.allowed_on_next_startup", value: false,
                   reason: "keeps browser-level sign-in off across restarts"),
        // The omnibox "AI Mode" (AIModeSettings: 1 = not allowed). Measured:
        // the eligibility request itself stops only with AimEnabled off
        // (main.swift); the setting keeps the feature off if it returns.
        Preference(name: "omnibox.ai_mode_settings", value: 1,
                   reason: "the omnibox AI Mode"),
        // Chromium's own omnibox suggestions (Sydora's command bar has its
        // own, opt-in ones).
        Preference(name: "search.suggest_enabled", value: false,
                   reason: "Chromium omnibox suggestions"),
        // Advertising APIs of the Privacy Sandbox: no interest groups,
        // topics or ad measurement for sites to read.
        Preference(name: "privacy_sandbox.m1.topics_enabled", value: false, reason: "Topics API (advertising)"),
        Preference(name: "privacy_sandbox.m1.fledge_enabled", value: false, reason: "Protected Audience (advertising)"),
        Preference(name: "privacy_sandbox.m1.ad_measurement_enabled", value: false, reason: "ad measurement"),
        // Off by default in Chromium; stated so that no later default or
        // migration turns them on silently.
        Preference(name: "url_keyed_anonymized_data_collection.enabled", value: false,
                   reason: "visited addresses sent to Google ('make searches and browsing better')"),
        Preference(name: "spellcheck.use_spelling_service", value: false,
                   reason: "typed text sent to Google's spelling service (macOS checks spelling locally)"),
        Preference(name: "alternate_error_pages.enabled", value: false,
                   reason: "failed addresses sent to Google for suggestions"),
    ]

    /// Registers the preferences for every profile, the ones loaded later
    /// included (before the first profile loads, from AppDelegate).
    static func apply() {
        for preference in preferences {
            OACProfile.setPreference(preference.name, value: preference.value)
        }
    }
}
