import AppKit
import SydoraLocalization
import Security
import SydoraSecurity

/// The key Chromium encrypts saved passwords, cookies, card numbers and a few
/// other values with ("v10" values). It is the password of the item
/// "Sydora Safe Storage" in the login keychain; Chromium reads it once per
/// launch (OACEngineSettings.keychainServiceName).
///
/// Why Sydora used Chromium's mock keychain (a fixed password) before: the
/// keychain lets the app that made an item read it without asking and asks
/// about every other app. An ad-hoc signed build is "another app" after every
/// rebuild, so macOS asked at every launch. An item made by a Developer ID
/// build trusts that build's designated requirement (bundle identifier and
/// team), so every later build signed the same way, updates included, reads it
/// without asking. So:
///   - Developer ID builds use the login keychain. They make the item
///     themselves, before Chromium starts; making it never asks.
///   - Ad-hoc builds (local builds, the self-test) keep the mock keychain,
///     unless `--login-keychain` asks for the real one or their data folder
///     was already moved to it (the marker file below): then the mock key
///     would make Chromium throw the data away.
///   - When the item exists but this build may not read it silently (it was
///     made by another signing identity), Sydora explains, macOS asks once,
///     and a Developer ID build puts the same secret into an item of its own,
///     so the question does not come back (adapted from Airc's
///     SafeStorageKey, Apache-2.0, see NOTICE).
///   - Data encrypted with the mock key is re-encrypted with the real one
///     before Chromium opens it (SafeStorageMigration).
///
/// Sydora (SydoraSecurity.LaunchPolicy): the everyday data folder always
/// uses the login keychain, whatever the signature or arguments, and never
/// continues on the mock key: without the real key it explains and offers to
/// try again or quit. Development folders (SYDORA_DATA_DIR) and the
/// self-test use keychain items of their own and may use the mock key, so the
/// everyday key is never used on a folder outside the everyday one, and a
/// copy of everyday data in a development folder is refused.
enum SafeStorage {
    /// The mock keychain's password (Chromium's MockAppleKeychain).
    static let mockPassword = Data("mock_password".utf8)
    /// Next to the profiles: present once the folder's data uses the login
    /// keychain's key.
    static let markerName = "Sydora Keychain.json"
    private static let copySuffix = ".new"

    static var service: String { LaunchPolicy.safeStorageService(brand: Brand.name, kind: AppPaths.launchKind) }
    static var account: String {
        switch AppPaths.launchKind {
        case .production: Brand.name
        case .development: Brand.name + " Dev"
        case .selfTest: Brand.name + " SelfTest"
        }
    }

    /// This launch: does Chromium use the login keychain, and with which
    /// password. Set by prepare(), before Chromium starts.
    nonisolated(unsafe) private(set) static var usesLoginKeychain = false
    nonisolated(unsafe) private(set) static var password = mockPassword
    nonisolated(unsafe) private(set) static var migration: SafeStorageMigration.Outcome = .notNeeded
    /// What happened with the keychain item at this launch (for the log and
    /// the self-test).
    nonisolated(unsafe) private(set) static var itemOutcome = "unused"

    /// The AES key Chromium derives from the password.
    static var key: Data { ArcProfileImport.derivedKey(password: password) }
    static var mockKey: Data { ArcProfileImport.derivedKey(password: mockPassword) }

    // MARK: Before Chromium starts

    /// Picks the keychain for this launch, reads or makes the key and moves
    /// data encrypted with the mock key over. May ask (dialogs) and may quit.
    @MainActor
    static func prepare(chromiumData: URL, arguments: [String]) {
        let marker = chromiumData.appendingPathComponent(markerName)
        adoptEarlierMarker(in: chromiumData, as: marker)
        let moved = FileManager.default.fileExists(atPath: marker.path)
        let teamSigned = signingTeam() != nil
        // Sydora: the launch kind decides (production: login keychain, always).
        let choice = LaunchPolicy.keychain(kind: AppPaths.launchKind, teamSigned: teamSigned, dataUsesLoginKey: moved,
                                           arguments: arguments)
        let required = choice == .loginRequired
        guard choice != .mock else {
            itemOutcome = "mock keychain"
            return
        }
        if moved, AppPaths.launchKind == .development, !markerMatches(marker) {
            // A development launch on data encrypted with another item's key
            // (a copy of the everyday profile, say): never with the everyday
            // key, and the mock key would throw the data away.
            refuseForeignData(chromiumData)
        }
        if let pid = SafeStorageMigration.chromiumOwner(of: chromiumData) {
            // Another Sydora has the folder; Chromium hands this launch over
            // to it. Touch nothing.
            // The secret stays unloaded (mock): an AI-control grant can't be
            // opened with it (AIControlSeal refuses weak secrets).
            log("Safe Storage: the data folder is in use by \(pid), not touching it")
            usesLoginKeychain = moved
            return
        }

        guard let secret = loadOrCreate(dataMoved: moved, teamSigned: teamSigned, required: required) else {
            if moved || required {
                // The mock key would make Chromium throw the data away.
                let alert = NSAlert()
                alert.messageText = L("Sydora kann seinen Schlüssel nicht anlegen.")
                alert.informativeText = L("Der Schlüsselbund hat „%@“ nicht angenommen (%@). Starte Sydora bitte noch einmal.", service, itemOutcome)
                NSApp.activate()
                alert.runModal()
                exit(1)
            }
            // Without the key: the data stays on the mock key for now (test
            // data only; see LaunchPolicy.onKeyFailure).
            log("Safe Storage: no key (\(itemOutcome)), mock keychain for this launch")
            return
        }

        if moved {
            migration = .alreadyDone
            SafeStorageMigration.removeBackup(in: chromiumData)
        } else {
            while true {
                migration = SafeStorageMigration.run(chromiumData: chromiumData, from: mockKey,
                                                     to: ArcProfileImport.derivedKey(password: secret))
                guard case .failed(let reason) = migration, required else { break }
                // Sydora: everyday data never opens on the mock key again.
                // Everything was put back; try again or quit.
                log("Safe Storage: moving the data to the new key failed (\(reason)); asking")
                if !askToRetryMove(reason) { exit(0) }
            }
            switch migration {
            case .failed(let reason):
                // Everything was put back; Chromium opens the data with the
                // mock key, as before. Tried again next launch.
                log("Safe Storage: moving the data to the new key failed (\(reason)), mock keychain for this launch")
                return
            default:
                let info: [String: Any] = ["keychainItem": service, "since": ISO8601DateFormatter().string(from: Date())]
                guard let data = try? JSONSerialization.data(withJSONObject: info),
                      (try? data.write(to: marker, options: .atomic)) != nil else {
                    // Without the marker the next launch would redo the move
                    // on data already moved: put the old data back.
                    SafeStorageMigration.restoreBackup(in: chromiumData)
                    migration = .failed("could not write \(markerName)")
                    if required {
                        // Sydora: the data is back on the mock key; never open
                        // everyday data with it. The next launch tries again.
                        log("Safe Storage: could not write the marker; asking")
                        if askToRetryMove(markerName) { relaunchAndExit() }
                        exit(0)
                    }
                    log("Safe Storage: could not write the marker, mock keychain for this launch")
                    return
                }
            }
        }
        usesLoginKeychain = true
        password = secret
        log("Safe Storage: login keychain (\(itemOutcome)), data: \(migration)")
    }

    /// The item's secret: read silently, made when missing, or asked for once.
    @MainActor
    private static func loadOrCreate(dataMoved: Bool, teamSigned: Bool, required: Bool) -> Data? {
        recoverInterruptedCopy()
        while true {
            let (status, secret) = silently { read(account) }
            if status == errSecSuccess, let secret, !secret.isEmpty {
                itemOutcome = "read"
                return secret
            }
            if status == errSecItemNotFound {
                if dataMoved && !askToStartOver() { exit(0) }
                // Chromium's own format: 16 random bytes, base64.
                var bytes = [UInt8](repeating: 0, count: 16)
                guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
                let secret = Data(Data(bytes).base64EncodedString().utf8)
                let added = add(account, secret)
                let (back, stored) = silently { read(account) }
                guard added == errSecSuccess, back == errSecSuccess, stored == secret else {
                    itemOutcome = "could not make the item (\(added), \(back))"
                    return nil
                }
                itemOutcome = "made"
                return secret
            }
            // The item exists, but this build would be asked.
            explainQuestion(teamSigned: teamSigned)
            let (asked, answer) = read(account)
            if asked == errSecSuccess, let answer, !answer.isEmpty {
                itemOutcome = "asked"
                if teamSigned { takeOver(answer) }
                return answer
            }
            itemOutcome = "declined (\(asked))"
            // Data still on the mock key can wait for the next launch; data
            // already on this key can't be opened without it. Sydora:
            // everyday data never waits on the mock key.
            guard dataMoved || required else { return nil }
            if !askToRetry() { exit(0) }
        }
    }

    // MARK: Dialogs

    @MainActor
    private static func explainQuestion(teamSigned: Bool) {
        let alert = NSAlert()
        alert.messageText = L("macOS fragt gleich nach dem Schlüssel von Sydora")
        alert.informativeText = L("""
            Deine gespeicherten Passwörter und Logins sind mit dem Schlüssel „%@“ aus deinem \
            Anmelde-Schlüsselbund verschlüsselt. Diese Sydora-Version darf ihn noch nicht lesen, deshalb fragt \
            macOS gleich nach deinem Mac-Passwort. Gib es ein und wähle „Immer erlauben“.
            """, service) + (teamSigned ? L(" Sydora übernimmt den Schlüssel danach, auch Updates fragen nicht mehr.") : "")
        alert.addButton(withTitle: L("Weiter"))
        NSApp.activate()
        alert.runModal()
    }

    /// The key of data already moved to the keychain is gone.
    @MainActor
    private static func askToStartOver() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L("Der Schlüssel „%@“ fehlt im Schlüsselbund.", service)
        alert.informativeText = L("""
            Mit ihm sind deine gespeicherten Passwörter und Logins verschlüsselt. Wenn du ihn aus einem Backup \
            deines Schlüsselbunds zurückholen kannst, beende Sydora und tu das zuerst. Mit einem neuen Schlüssel \
            lassen sich die bisherigen Passwörter und Logins nicht mehr lesen.
            """)
        alert.addButton(withTitle: L("Beenden"))
        let startOver = alert.addButton(withTitle: L("Neuen Schlüssel anlegen"))
        startOver.hasDestructiveAction = true
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    @MainActor
    private static func askToRetry() -> Bool {
        let alert = NSAlert()
        alert.messageText = L("Sydora kann seinen Schlüssel nicht lesen.")
        alert.informativeText = L("""
            Ohne den Schlüssel „%@“ aus deinem Anmelde-Schlüsselbund lassen sich deine Passwörter und \
            Logins nicht öffnen. Versuch es noch einmal und wähle „Immer erlauben“, oder beende Sydora.
            """, service)
        alert.addButton(withTitle: L("Erneut versuchen"))
        alert.addButton(withTitle: L("Beenden"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Sydora: moving everyday data to the keychain's key failed. The data
    /// is untouched (on the old key); it opens only once the move worked.
    @MainActor
    private static func askToRetryMove(_ reason: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = L("Sydora konnte deine Daten nicht mit dem Schlüsselbund schützen.")
        alert.informativeText = L("""
            Deine Passwörter und Logins sollen mit dem Schlüssel „%@“ aus deinem Anmelde-Schlüsselbund verschlüsselt \
            werden. Das hat nicht geklappt (%@); deine Daten sind unverändert. Ohne diesen Schutz öffnet Sydora sie \
            nicht. Prüfe, ob genug Speicherplatz frei ist, und versuch es noch einmal.
            """, service, reason)
        alert.addButton(withTitle: L("Erneut versuchen"))
        alert.addButton(withTitle: L("Beenden"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Sydora: a development folder holds data encrypted with another
    /// keychain item's key. Quit, or put the folder aside (not deleted) and
    /// start this development folder empty.
    @MainActor
    private static func refuseForeignData(_ chromiumData: URL) -> Never {
        log("Safe Storage: development data folder encrypted with another keychain item; refusing")
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L("Dieser Entwicklungsordner enthält Daten eines anderen Profils.")
        alert.informativeText = L("""
            Die Daten in %@ sind mit einem anderen Schlüssel verschlüsselt, etwa als Kopie deines Alltagsprofils. \
            Entwicklungs-Builds öffnen sie nicht, damit dein Alltagsschlüssel nie außerhalb deines Alltagsprofils \
            benutzt wird. Du kannst den Ordner beiseitelegen (er wird umbenannt, nicht gelöscht) und leer starten.
            """, chromiumData.deletingLastPathComponent().path)
        alert.addButton(withTitle: L("Beenden"))
        let aside = alert.addButton(withTitle: L("Beiseitelegen und leer starten"))
        aside.hasDestructiveAction = true
        NSApp.activate()
        guard alert.runModal() == .alertSecondButtonReturn else { exit(0) }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let target = chromiumData.deletingLastPathComponent().appendingPathComponent("Chromium.set-aside-\(stamp)")
        do {
            try FileManager.default.moveItem(at: chromiumData, to: target)
            log("Safe Storage: moved the foreign data to \(target.lastPathComponent)")
            relaunchAndExit()
        } catch {
            log("Safe Storage: could not set the data aside: \(error)")
            exit(1)
        }
    }

    /// The folder's marker names the item its data was moved to.
    /// A marker saved under an earlier app name (LaunchPolicy.earlierMarker)
    /// is copied to this name before the launch reads it; the old file stays.
    private static func adoptEarlierMarker(in chromiumData: URL, as marker: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: chromiumData.path),
              let earlier = LaunchPolicy.earlierMarker(names: names, current: markerName, service: service, item: { name in
                  let data = try? Data(contentsOf: chromiumData.appendingPathComponent(name))
                  let info = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                  return info?["keychainItem"] as? String
              }) else { return }
        do {
            try FileManager.default.copyItem(at: chromiumData.appendingPathComponent(earlier), to: marker)
            log("Safe Storage: adopted the marker \(earlier)")
        } catch {
            log("Safe Storage: could not adopt the marker \(earlier): \(error)")
        }
    }

    private static func markerMatches(_ marker: URL) -> Bool {
        let info = (try? Data(contentsOf: marker)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return LaunchPolicy.markerMatches(markerService: info?["keychainItem"] as? String, service: service)
    }

    /// Starts this app again with the same arguments and environment, and
    /// ends this process (before Chromium started).
    private static func relaunchAndExit() -> Never {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = Array(CommandLine.arguments.dropFirst())
        try? process.run()
        exit(0)
    }

    // MARK: Taking the item over (Developer ID builds)

    /// Puts |secret| into an item made by this build, in place of one made by
    /// another signing identity, so this build and its updates read it
    /// without asking. The copy is read back before the old item goes; a copy
    /// left by an interrupted take-over is put back at the next launch.
    private static func takeOver(_ secret: Data) {
        let copy = account + copySuffix
        _ = delete(copy)
        guard add(copy, secret) == errSecSuccess else { return }
        let (back, stored) = silently { read(copy) }
        guard back == errSecSuccess, stored == secret else {
            _ = delete(copy)
            return
        }
        guard delete(account) == errSecSuccess else {
            _ = delete(copy)
            return
        }
        if rename(from: copy, to: account) != errSecSuccess {
            // The secret is still here: add it under the real name.
            if add(account, secret) == errSecSuccess { _ = delete(copy) }
        }
        let (check, again) = silently { read(account) }
        itemOutcome = check == errSecSuccess && again == secret ? "asked, taken over" : "asked, take-over failed (\(check))"
    }

    /// The original is gone but a copy waits: rename it back.
    private static func recoverInterruptedCopy() {
        let copy = account + copySuffix
        guard silently({ read(account).0 }) == errSecItemNotFound else { return }
        let (status, secret) = silently { read(copy) }
        guard status == errSecSuccess, let secret else { return }
        if rename(from: copy, to: account) == errSecSuccess || add(account, secret) == errSecSuccess {
            _ = delete(copy)
        }
    }

    // MARK: Keychain calls (the login keychain, as Chromium uses it)

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecMatchLimit as String: kSecMatchLimitOne]
    }

    private static func read(_ account: String) -> (OSStatus, Data?) {
        var q = query(account)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        return (status, result as? Data)
    }

    /// As Chromium makes it (KeychainV2::AddGenericPassword).
    private static func add(_ account: String, _ secret: Data) -> OSStatus {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecValueData as String: secret,
                                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
                                kSecAttrService as String: service, kSecAttrAccount as String: account,
                                kSecAttrLabel as String: service]
        return SecItemAdd(q as CFDictionary, nil)
    }

    /// Deleting never reads the secret, so it never asks.
    @discardableResult
    static func delete(_ account: String) -> OSStatus {
        var q = query(account)
        q[kSecReturnRef as String] = true
        var ref: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &ref)
        guard status == errSecSuccess, let ref else { return status }
        return SecKeychainItemDelete(ref as! SecKeychainItem)
    }

    private static func rename(from: String, to: String) -> OSStatus {
        var q = query(from)
        q.removeValue(forKey: kSecMatchLimit as String)
        return SecItemUpdate(q as CFDictionary, [kSecAttrAccount as String: to] as CFDictionary)
    }

    /// |body| with the keychain's questions off: what would ask fails
    /// instead. Process-wide, so only before Chromium starts.
    private static func silently<T>(_ body: () -> T) -> T {
        var allowed = DarwinBoolean(true)
        SecKeychainGetUserInteractionAllowed(&allowed)
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(allowed.boolValue) }
        return body()
    }

    /// The self-test's item, read without asking (nil when missing).
    static func readSilently() -> Data? {
        let (status, secret) = silently { read(account) }
        return status == errSecSuccess ? secret : nil
    }

    /// The team that signed this build; nil for ad-hoc signatures.
    static func signingTeam() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any] else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
