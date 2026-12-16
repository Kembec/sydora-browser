import CryptoKit
import Foundation
import Security

/// Where each profile's library key lives. One key per profile: deleting
/// it makes that profile's records unreadable even where a copy of the
/// files survives (erasure by key).
public protocol LibraryKeyProvider: Sendable {
    /// The profile's key; with `create`, made on first use.
    func key(for profile: ProfileScope, create: Bool) throws -> SymmetricKey?
    func deleteKey(for profile: ProfileScope) throws
}

/// Keys in the login keychain, as Chromium keeps its Safe Storage key:
/// readable by this app's signature, never synchronized to iCloud. The
/// login keychain is a file that Time Machine backs up, which is why the
/// records' folder is excluded from backups (`RecordFiles.prepare`). The
/// data protection keychain would need an access-group entitlement the app
/// does not have. The account name is a digest: no profile name is written
/// to the keychain.
public struct KeychainKeyProvider: LibraryKeyProvider {
    public let service: String

    /// `service` comes from the app's identity (sydora/identity.env), never
    /// a literal here.
    public init(service: String) {
        self.service = service
    }

    public func key(for profile: ProfileScope, create: Bool) throws -> SymmetricKey? {
        let account = "transcripts." + ProfileDigest.of(profile)
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound else { throw LibraryError.keyUnavailable }
        guard create else { return nil }
        let key = SymmetricKey(size: .bits256)
        var add = baseQuery(account)
        add[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw LibraryError.keyUnavailable }
        return key
    }

    public func deleteKey(for profile: ProfileScope) throws {
        let status = SecItemDelete(baseQuery("transcripts." + ProfileDigest.of(profile)) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LibraryError.keyUnavailable }
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }
}

/// Keys that live only in memory: tests and synthetic runs, never everyday data.
public final class EphemeralKeyProvider: LibraryKeyProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: SymmetricKey] = [:]

    public init() {}

    public func key(for profile: ProfileScope, create: Bool) throws -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if let key = keys[profile.profile] { return key }
        guard create else { return nil }
        let key = SymmetricKey(size: .bits256)
        keys[profile.profile] = key
        return key
    }

    public func deleteKey(for profile: ProfileScope) throws {
        lock.lock()
        defer { lock.unlock() }
        keys[profile.profile] = nil
    }
}

/// A profile's name never reaches the disk or the keychain: its digest does.
enum ProfileDigest {
    static func of(_ scope: ProfileScope) -> String {
        let digest = SHA256.hash(data: Data(("sydora.transcripts.profile:" + scope.profile).utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
