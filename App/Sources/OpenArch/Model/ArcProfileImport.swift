import AppKit
import OpenArchLocalization
import Darwin
import CommonCrypto
import Security
import SQLite3

/// The full import from Arc: logins and cookies, saved passwords, autofill,
/// history, website data (local storage, IndexedDB, service workers) and the
/// installed extensions with their settings, of every Arc profile a space
/// uses, each into the profile directory ArcImporter gave it.
///
/// Arc and OpenArch are both Chromium 156, so Arc's profile files can be used
/// as they are, except for values Chromium encrypts with a key from the macOS
/// keychain. Those are decrypted with Arc's key ("Arc Safe Storage") and
/// encrypted again with OpenArch's ("OpenArch Safe Storage", SafeStorage).Chromium must not run while its profile
/// changes, so the import runs at the next launch, before Chromium starts.
enum ArcProfileImport {
    static let arcProfile = ArcImporter.userData.appendingPathComponent("Default")
    static let arcBundleID = "company.thebrowser.Browser"
    private static let pendingKey = "pendingArcProfileImport"
    /// The scheduled import: OpenArch's profile directory for each of Arc's,
    /// by Arc's directory.
    private static let targetsKey = "pendingArcProfileImportTargets"
    /// Where an import scheduled by an older version goes (Arc's Default only).
    private static let targetKey = "pendingArcProfileImportTarget"
    private static let resultKey = "arcProfileImportResult"

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: arcProfile.appendingPathComponent("Preferences").path)
    }

    static var isPending: Bool {
        UserDefaults.standard.bool(forKey: pendingKey)
    }

    /// The summary of an import that ran at this launch, once.
    static func takeResult() -> String? {
        defer { UserDefaults.standard.removeObject(forKey: resultKey) }
        return UserDefaults.standard.string(forKey: resultKey)
    }

    /// The Arc profiles to import, by Arc's directory, with the directory
    /// each goes into: of |directories| (ArcImporter.Summary's, by Arc's
    /// key), those whose folder is in |userData|. Arc's hidden profile of its
    /// own, and profiles of another Mac (synced favorites), are left out.
    static func profiles(for directories: [String: String], userData: URL = ArcImporter.userData) -> [String: String] {
        let names = ArcImporter.profileNames(userData: userData)
        var result: [String: String] = [:]
        for (key, target) in directories {
            let source = key == "default" ? "Default" : key
            guard names[source] != ArcImporter.systemProfileName,
                  FileManager.default.fileExists(atPath: userData.appendingPathComponent(source)
                      .appendingPathComponent("Preferences").path) else { continue }
            result[source] = target
        }
        return result
    }

    /// Asks for the import of |profiles| (by Arc's directory, see
    /// profiles(for:)) at the next launch and restarts OpenArch.
    @MainActor
    static func scheduleAndRelaunch(profiles: [String: String]) {
        UserDefaults.standard.set(true, forKey: pendingKey)
        UserDefaults.standard.set(profiles, forKey: targetsKey)
        UserDefaults.standard.removeObject(forKey: targetKey)
        UserDefaults.standard.synchronize()
        let pid = ProcessInfo.processInfo.processIdentifier
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
                              Bundle.main.bundleURL.path]
        try? relaunch.run()
        NSApp.terminate(nil)
    }

    // MARK: Running the import (before Chromium starts)

    struct Summary {
        var cookies = 0
        var passwords = 0
        var cards = 0
        var historyEntries = 0
        var extensions = 0
        var undecryptable = 0

        static func + (a: Self, b: Self) -> Self {
            Summary(cookies: a.cookies + b.cookies, passwords: a.passwords + b.passwords, cards: a.cards + b.cards,
                    historyEntries: a.historyEntries + b.historyEntries, extensions: a.extensions + b.extensions,
                    undecryptable: a.undecryptable + b.undecryptable)
        }

        var text: String {
            L("%lld Cookies (Logins), %lld Passwörter, %lld Verlaufseinträge und %lld Extensions mit ihren Einstellungen.%@",
              cookies, passwords, historyEntries, extensions,
              undecryptable > 0 ? L(" %lld Werte ließen sich nicht entschlüsseln und wurden ausgelassen.", undecryptable) : "")
        }
    }

    enum ImportError: LocalizedError {
        case noKeychainAccess(String, OSStatus)
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .noKeychainAccess(let service, let status):
                L("Der Schlüssel „%@“ konnte nicht aus dem Schlüsselbund gelesen werden (%@). Ohne ihn lassen sich Logins und Passwörter nicht übernehmen.", service, String(status))
            case .copyFailed(let detail):
                L("Das Arc-Profil konnte nicht kopiert werden: %@", detail)
            }
        }
    }

    /// Profile entries that are caches, or that would make Chromium restore
    /// Arc's own windows.
    private static let skipped: Set<String> = [
        "Cache", "Code Cache", "GPUCache", "DawnWebGPUCache", "DawnGraphiteCache", "GrShaderCache", "ShaderCache",
        "Sessions", "Sessions_Encrypted", "Current Session", "Current Tabs", "Last Session", "Last Tabs",
        "WebRTC Logs", "GCM Store", "LOCK", "LOG", "LOG.old", "SingletonLock", "SingletonCookie", "SingletonSocket",
    ]

    /// Runs a scheduled import into |chromiumData|. Call before Chromium
    /// starts.
    static func runIfPending(chromiumData: URL, history: (URL) -> Int) {
        guard isPending else { return }
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: pendingKey)
        let profiles = defaults.dictionary(forKey: targetsKey) as? [String: String]
            ?? ["Default": defaults.string(forKey: targetKey) ?? "Default"]
        defaults.removeObject(forKey: targetsKey)
        defaults.removeObject(forKey: targetKey)
        let message: String
        do {
            let summary = try run(profiles, into: chromiumData, history: history)
            message = L("Aus Arc übernommen: %@", summary.text)
        } catch {
            message = L("Der vollständige Import ist fehlgeschlagen. %@", error.localizedDescription)
        }
        UserDefaults.standard.set(message, forKey: resultKey)
    }

    /// Imports each of |profiles| (Arc's directory in |userData|: OpenArch's
    /// in |chromiumData|), one after the other. Arc's key is read once, and
    /// not at all without a profile to import.
    static func run(_ profiles: [String: String], from userData: URL = ArcImporter.userData, into chromiumData: URL,
                    key: Data? = nil, progress: (@Sendable (Double, String) -> Void)? = nil,
                    history: (URL) -> Int) throws -> Summary {
        guard !profiles.isEmpty else { return Summary() }
        progress?(0.05, L("Schlüssel von Arc"))
        let arcKey = try key ?? keychainKey(service: "Arc Safe Storage")
        let order = profiles.keys.sorted()
        var total = Summary()
        for (index, source) in order.enumerated() {
            let share = 1 / Double(order.count)
            let step: (@Sendable (Double, String) -> Void)? = progress.map { report in
                { @Sendable value, label in report((Double(index) + value) * share, label) }
            }
            let summary = try run(into: chromiumData.appendingPathComponent(profiles[source] ?? source),
                                  from: userData.appendingPathComponent(source), key: arcKey, progress: step, history: history)
            total = total + summary
        }
        return total
    }

    /// |source| and |key|: Arc's profile and its key (the self-test brings
    /// its own). |progress| hears what is being done, 0–1.
    static func run(into target: URL, from source: URL = arcProfile, key: Data? = nil,
                    progress: (@Sendable (Double, String) -> Void)? = nil, history: (URL) -> Int) throws -> Summary {
        progress?(0.05, L("Schlüssel von Arc"))
        let arcKey = try key ?? keychainKey(service: "Arc Safe Storage")
        // The login keychain's key, or the mock key where this launch still
        // uses it (SafeStorage.prepare runs first).
        let openArchKey = SafeStorage.key
        let fm = FileManager.default

        // Keep what OpenArch had, under the directory's own name: an import
        // done again must not lose what was added since.
        if fm.fileExists(atPath: target.path) {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            let backup = target.deletingLastPathComponent()
                .appendingPathComponent("\(target.lastPathComponent) (vor Arc-Import \(formatter.string(from: Date())))")
            do {
                try fm.moveItem(at: target, to: backup)
            } catch {
                throw ImportError.copyFailed("\(target.lastPathComponent): \(error.localizedDescription)")
            }
        }
        progress?(0.15, "Profil kopieren")
        try cloneProfile(into: target, from: source)

        // Every encrypted value of every database, as the move to the login
        // keychain does it (SafeStorageMigration), not only the columns
        // known today. Values Arc's key does not open stay as they were.
        var summary = Summary()
        let databases = SafeStorageMigration.databases
        for (index, name) in databases.enumerated() {
            let url = target.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path) else { continue }
            progress?(0.3 + 0.5 * Double(index) / Double(databases.count),
                      name.hasSuffix("Cookies") ? L("Logins") : name.hasPrefix("Login Data") ? L("Passwörter") : L("Formulardaten"))
            do {
                let (moved, skipped) = try SafeStorageMigration.reencrypt(database: url, from: arcKey, to: openArchKey)
                if name.hasSuffix("Cookies") {
                    summary.cookies += moved
                } else if name.hasPrefix("Login Data") {
                    summary.passwords += moved
                } else {
                    summary.cards += moved
                }
                summary.undecryptable += skipped
            } catch {
                // That database keeps Arc's values, which Chromium cannot
                // open: as if they could not be decrypted.
                log("Arc import: \(error)")
                summary.undecryptable += 1
            }
        }
        // The protected preferences' hashes (which extensions are installed,
        // homepage, search engine) are encrypted with the same key: with
        // Arc's left in, Chromium resets them at start and deletes every
        // extension.
        let (hashes, badHashes) = reencryptPreferenceHashes(in: target, from: arcKey, to: openArchKey)
        summary.undecryptable += badHashes
        log("Arc import: \(hashes) preference hashes moved to \(Brand.name)'s key, \(badHashes) not")
        progress?(0.85, "Verlauf")
        summary.historyEntries = history(target.appendingPathComponent("History"))
        summary.extensions = ((try? fm.contentsOfDirectory(atPath: target.appendingPathComponent("Extensions").path)) ?? [])
            .filter { $0.count == 32 }.count
        return summary
    }

    /// Copies Arc's profile without caches and session files. APFS clones:
    /// instant, and no extra space until files change.
    static func cloneProfile(into target: URL, from profile: URL = arcProfile) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let entries = (try? fm.contentsOfDirectory(atPath: profile.path)) ?? []
        for name in entries where !skipped.contains(name) && !name.hasPrefix(".") {
            let source = profile.appendingPathComponent(name).path
            let destination = target.appendingPathComponent(name).path
            // Clone file by file (copy-on-write); copies only where APFS
            // cannot clone.
            let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE)
            guard copyfile(source, destination, nil, flags) == 0 else {
                throw ImportError.copyFailed("\(name): \(String(cString: strerror(errno)))")
            }
        }
    }

    // MARK: Chromium's encryption (OSCrypt on macOS)

    /// The keychain password Chromium uses for |service|; macOS asks the
    /// user once whether OpenArch may read it.
    static func keychainKey(service: String) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let password = result as? Data else {
            throw ImportError.noKeychainAccess(service, status)
        }
        return derivedKey(password: password)
    }

    /// PBKDF2-SHA1 with Chromium's fixed salt and iteration count.
    static func derivedKey(password: Data) -> Data {
        var key = Data(count: kCCKeySizeAES128)
        let salt = Data("saltysalt".utf8)
        _ = key.withUnsafeMutableBytes { keyBytes in
            password.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passwordBytes.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                         saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                         keyBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), kCCKeySizeAES128)
                }
            }
        }
        return key
    }

    /// AES-128-CBC with PKCS#7 padding and an IV of 16 spaces.
    static func aes(_ operation: CCOperation, _ data: Data, key: Data) -> Data? {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let outputCount = output.count
        let status = output.withUnsafeMutableBytes { outputBytes in
            data.withUnsafeBytes { dataBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                dataBytes.baseAddress, data.count, outputBytes.baseAddress, outputCount, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(written)
    }

    /// Re-encrypts the "…encrypted_hash" values (base64 of "v10" + AES) under
    /// "protection" in a profile's Secure Preferences and Preferences, in
    /// place in the text, so that nothing else in the files changes (the
    /// other hashes cover the exact values). Returns how many were
    /// converted and how many could not be decrypted (left as they were).
    static func reencryptPreferenceHashes(in profile: URL, from oldKey: Data, to newKey: Data) -> (Int, Int) {
        var moved = 0, failed = 0
        for name in ["Secure Preferences", "Preferences"] {
            let file = profile.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: file), var text = String(data: data, encoding: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let protection = json["protection"] else { continue }
            var values = Set<String>()
            func collect(_ value: Any, underHash: Bool) {
                if let dict = value as? [String: Any] {
                    for (key, inner) in dict { collect(inner, underHash: underHash || key.hasSuffix("encrypted_hash")) }
                } else if underHash, let string = value as? String {
                    values.insert(string)
                }
            }
            collect(protection, underHash: false)
            var changed = false
            for value in values {
                guard let raw = Data(base64Encoded: value), raw.starts(with: Data("v10".utf8)) else { continue }
                guard let plain = aes(CCOperation(kCCDecrypt), raw.dropFirst(3), key: oldKey),
                      let encrypted = aes(CCOperation(kCCEncrypt), plain, key: newKey) else {
                    failed += 1
                    continue
                }
                let replacement = (Data("v10".utf8) + encrypted).base64EncodedString()
                let before = text
                text = text.replacingOccurrences(of: "\"\(value)\"", with: "\"\(replacement)\"")
                if text != before { moved += 1; changed = true } else { failed += 1 }
            }
            if changed { try? Data(text.utf8).write(to: file, options: .atomic) }
        }
        return (moved, failed)
    }

    /// Re-encrypts Chromium's "v10" values in one column. Returns how many
    /// values were converted and how many could not be decrypted (those are
    /// cleared, so Chromium does not choke on them).
    static func reencryptColumn(database: URL, table: String, column: String, from oldKey: Data, to newKey: Data) -> (Int, Int) {
        var db: OpaquePointer?
        guard sqlite3_open(database.path, &db) == SQLITE_OK else { return (0, 0) }
        defer { sqlite3_close(db) }
        var select: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT rowid, \(column) FROM \(table)", -1, &select, nil) == SQLITE_OK else {
            return (0, 0)
        }
        var updates: [(Int64, Data)] = []
        var failed = 0
        let prefix = Data("v10".utf8)
        while sqlite3_step(select) == SQLITE_ROW {
            let rowid = sqlite3_column_int64(select, 0)
            guard let bytes = sqlite3_column_blob(select, 1) else { continue }
            let value = Data(bytes: bytes, count: Int(sqlite3_column_bytes(select, 1)))
            guard value.starts(with: prefix) else { continue }
            if let plain = aes(CCOperation(kCCDecrypt), value.dropFirst(3), key: oldKey),
               let encrypted = aes(CCOperation(kCCEncrypt), plain, key: newKey) {
                updates.append((rowid, prefix + encrypted))
            } else {
                updates.append((rowid, Data()))
                failed += 1
            }
        }
        sqlite3_finalize(select)

        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        var update: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE \(table) SET \(column) = ?1 WHERE rowid = ?2", -1, &update, nil)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (rowid, data) in updates {
            _ = data.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32(data.count), transient) }
            sqlite3_bind_int64(update, 2, rowid)
            sqlite3_step(update)
            sqlite3_reset(update)
        }
        sqlite3_finalize(update)
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
        return (updates.count - failed, failed)
    }
}
