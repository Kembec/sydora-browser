import Foundation

/// What kind of launch this is. The kind decides which keychain item the
/// launch may use, which command-line switches reach Chromium and whether
/// the DevTools port may open, so it must come from facts an unprivileged
/// local process cannot fake into "production with extras".
public enum LaunchKind: String, Sendable, Equatable {
    /// The everyday data folder of an installed build.
    case production
    /// A data folder of its own (`SYDORA_DATA_DIR`, sydora/dev/run.sh).
    case development
    /// The self-test's own folder (`--selftest`).
    case selfTest
}

/// Launch hardening. Background: Chromium's
/// `KeychainKeyProviderUserDataDirProtection` refuses the keychain key when
/// Chrome runs on a user-data-dir of its own, because "Chrome started on a
/// copied profile with extra switches" is how infostealers make Chrome
/// decrypt cookies for them. Sydora always runs on a data folder of its own,
/// so it has to switch that feature off (cookies would be lost); these rules
/// are the compensating controls, enforced on Sydora's side:
///
/// 1. The production keychain item is only ever used for the canonical
///    production data folder. Development and self-test launches use items of
///    their own, so a profile copied into another folder can't be opened
///    with the production key.
/// 2. A production launch passes no command-line switches to Chromium
///    (`--remote-debugging-port`, `--load-extension`, `--remote-allow-origins`
///    …) and ignores Cocoa's argument domain (`-key value`).
/// 3. A production launch opens the DevTools port only for a sealed, unexpired
///    AI-control grant (`AIControlSeal`), never for a plain preference that
///    `defaults write` could set.
/// 4. A production launch never falls back to Chromium's mock keychain (a
///    fixed, public password): without the real key it stops and guides.
public enum LaunchPolicy {
    /// Facts about this launch, gathered before anything else runs.
    public struct Facts: Sendable, Equatable {
        public var isSelfTest: Bool
        /// `SYDORA_DATA_DIR`, when set.
        public var customDataDirectory: String?
        /// Where the everyday data folder of this build lives.
        public var defaultDataDirectory: String

        public init(isSelfTest: Bool, customDataDirectory: String?, defaultDataDirectory: String) {
            self.isSelfTest = isSelfTest
            self.customDataDirectory = customDataDirectory
            self.defaultDataDirectory = defaultDataDirectory
        }
    }

    public static func kind(_ facts: Facts) -> LaunchKind {
        if facts.isSelfTest { return .selfTest }
        guard let custom = facts.customDataDirectory, !custom.isEmpty else { return .production }
        // SYDORA_DATA_DIR pointing at the everyday folder (or a path that
        // resolves to it) is the everyday folder: production rules apply.
        return sameFolder(custom, facts.defaultDataDirectory) ? .production : .development
    }

    /// Two spellings of one folder: equal paths ignoring case (APFS is
    /// case-insensitive by default), or the same file on disk (firmlinks
    /// such as /System/Volumes/Data, hard links). Erring towards "same" only
    /// applies production rules to a development folder.
    static func sameFolder(_ a: String, _ b: String) -> Bool {
        let (ca, cb) = (canonical(a), canonical(b))
        if ca.lowercased() == cb.lowercased() { return true }
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let ia = try? URL(fileURLWithPath: ca).resourceValues(forKeys: key).fileResourceIdentifier,
              let ib = try? URL(fileURLWithPath: cb).resourceValues(forKeys: key).fileResourceIdentifier else { return false }
        return ia.isEqual(ib)
    }

    static func canonical(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        var result = url.path
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }

    // MARK: Keychain

    /// The keychain item (service name) a launch of |kind| uses for its
    /// Safe Storage key.
    public static func safeStorageService(brand: String, kind: LaunchKind) -> String {
        switch kind {
        case .production: brand + " Safe Storage"
        case .development: brand + " Dev Safe Storage"
        case .selfTest: brand + " SelfTest Safe Storage"
        }
    }

    public enum KeychainChoice: Sendable, Equatable {
        /// The login keychain; nothing else is acceptable.
        case loginRequired
        /// The login keychain, falling back to the mock keychain (logged)
        /// when it can't be had. Only for data that is not the user's.
        case loginPreferred
        /// Chromium's mock keychain (a fixed password): test data only.
        case mock
    }

    /// Which keychain a launch uses. |dataUsesLoginKey| is the marker file
    /// next to the profiles; |teamSigned| a Developer ID signature.
    public static func keychain(kind: LaunchKind, teamSigned: Bool, dataUsesLoginKey: Bool,
                                arguments: [String]) -> KeychainChoice {
        switch kind {
        case .production:
            // --mock-keychain is ignored: an argument must never downgrade
            // the protection of everyday data.
            return .loginRequired
        case .development, .selfTest:
            if dataUsesLoginKey { return .loginRequired }
            if arguments.contains("--login-keychain") { return .loginPreferred }
            if arguments.contains("--mock-keychain") { return .mock }
            return teamSigned ? .loginPreferred : .mock
        }
    }

    /// What to do when the login keychain's key can't be had, or moving the
    /// data over to it failed.
    public enum KeyFailure: Sendable, Equatable {
        /// Explain, offer to try again or quit. Never continue without it.
        case stopAndGuide
        /// Log it and continue on the mock key, as before (test data).
        case continueOnMock
    }

    public static func onKeyFailure(_ choice: KeychainChoice) -> KeyFailure {
        choice == .loginRequired ? .stopAndGuide : .continueOnMock
    }

    /// A data folder's marker names the keychain item its data is encrypted
    /// with. Opening it with another item's key would make Chromium throw
    /// the data away, and opening a production folder's copy with the
    /// production key is the attack rule 1 prevents: refuse both.
    public static func markerMatches(markerService: String?, service: String) -> Bool {
        guard let markerService, !markerService.isEmpty else { return true }
        return markerService == service
    }

    /// The marker's file name carries the app's name, so renaming the app
    /// renamed it: a folder moved to the keychain under the earlier name has
    /// only that file. Without it the launch would think the data still
    /// on the mock key and move it again, garbling the values that happen
    /// to decrypt with the mock key. Of |names| (the data folder's files),
    /// the first other "… Keychain.json" whose item (|item|) is |service|;
    /// nil when |current| is there or none names this item.
    public static func earlierMarker(names: [String], current: String, service: String,
                                     item: (String) -> String?) -> String? {
        guard !names.contains(current) else { return nil }
        return names.first { name in
            name != current && name.hasSuffix(" Keychain.json") && item(name) == service && !service.isEmpty
        }
    }

    // MARK: Command line

    /// The process arguments Chromium may see. Production: only the
    /// executable, nothing a caller added. Other kinds: unchanged.
    public static func engineArguments(_ arguments: [String], kind: LaunchKind) -> (kept: [String], dropped: [String]) {
        guard kind == .production, let first = arguments.first else { return (arguments, []) }
        return ([first], Array(arguments.dropFirst()))
    }

    /// The DevTools port to open. Production: only the port of a valid
    /// sealed AI-control grant. Others: `--remote-debugging-port N` from the
    /// command line first, then the grant.
    public static func remoteDebuggingPort(kind: LaunchKind, arguments: [String], grantedPort: Int?) -> Int {
        if kind != .production,
           let index = arguments.firstIndex(of: "--remote-debugging-port"), index + 1 < arguments.count,
           let port = Int(arguments[index + 1]), (1...65535).contains(port) {
            return port
        }
        if kind != .production, let inline = arguments.first(where: { $0.hasPrefix("--remote-debugging-port=") }),
           let port = Int(inline.dropFirst("--remote-debugging-port=".count)), (1...65535).contains(port) {
            return port
        }
        guard let grantedPort, (1024...65535).contains(grantedPort) else { return 0 }
        return grantedPort
    }
}
