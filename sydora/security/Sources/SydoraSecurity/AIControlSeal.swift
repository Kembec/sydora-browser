import CryptoKit
import Foundation

/// AI control (the DevTools port for outside agents) as a sealed, expiring
/// grant instead of a plain preference. Any process of the user can write
/// preferences (`defaults write`) or pass them as arguments (`-key value`),
/// and with the port open it could read every cookie, decrypted. The seal is
/// an HMAC with a key derived from the Safe Storage secret, which only this
/// app may read from the keychain without asking: another process can't make
/// a valid grant, extend one, or move it to another port.
public enum AIControlSeal {
    /// How long a grant lasts unless the caller asks for less.
    public static let defaultLifetime: TimeInterval = 12 * 60 * 60
    /// The longest a grant may last.
    public static let maximumLifetime: TimeInterval = 24 * 60 * 60
    /// Clock skew tolerated for a grant "issued in the future".
    static let skew: TimeInterval = 5 * 60

    public struct Grant: Codable, Sendable, Equatable {
        public var port: Int
        public var issuedAt: Date
        public var expiresAt: Date

        public init(port: Int, issuedAt: Date, expiresAt: Date) {
            self.port = port
            self.issuedAt = issuedAt
            self.expiresAt = expiresAt
        }
    }

    private struct Sealed: Codable {
        var grant: Grant
        var mac: String
    }

    static func key(secret: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret),
                               salt: Data("sydora".utf8), info: Data("ai-control/v1".utf8), outputByteCount: 32)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    private static func mac(_ grant: Grant, secret: Data) throws -> Data {
        let body = try encoder().encode(grant)
        return Data(HMAC<SHA256>.authenticationCode(for: body, using: key(secret: secret)))
    }

    /// A new grant for |port|, valid from |now| for |lifetime| (capped).
    /// Chromium's Safe Storage secret is 16 random bytes, base64: 24 bytes.
    public static let minimumSecretLength = 20

    public static func seal(port: Int, now: Date = Date(), lifetime: TimeInterval = defaultLifetime,
                            secret: Data) throws -> Data {
        guard secret.count >= minimumSecretLength else { throw Rejection.weakSecret }
        // Whole seconds, so the signed JSON is the same after a round trip.
        let issued = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        let grant = Grant(port: port, issuedAt: issued,
                          expiresAt: issued.addingTimeInterval(min(max(lifetime, 60), maximumLifetime).rounded(.down)))
        let sealed = Sealed(grant: grant, mac: try mac(grant, secret: secret).base64EncodedString())
        return try encoder().encode(sealed)
    }

    public enum Rejection: Error, Equatable {
        case malformed, badSeal, expired, notYetValid, tooLong, badPort
        /// The secret is empty or too short to be the keychain's (Chromium's
        /// mock keychain password, a public value, is 13 bytes).
        case weakSecret
    }

    /// The grant in |data| if it is authentic and current, else why not.
    public static func open(_ data: Data, now: Date = Date(), secret: Data) -> Result<Grant, Rejection> {
        guard secret.count >= minimumSecretLength else { return .failure(.weakSecret) }
        guard let sealed = try? decoder().decode(Sealed.self, from: data),
              let given = Data(base64Encoded: sealed.mac) else { return .failure(.malformed) }
        // Constant-time comparison (CryptoKit's).
        guard let body = try? encoder().encode(sealed.grant),
              HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: body, using: key(secret: secret)) else {
            return .failure(.badSeal)
        }
        let grant = sealed.grant
        guard (1024...65535).contains(grant.port) else { return .failure(.badPort) }
        guard grant.expiresAt.timeIntervalSince(grant.issuedAt) <= maximumLifetime + 1 else { return .failure(.tooLong) }
        guard grant.issuedAt <= now.addingTimeInterval(skew) else { return .failure(.notYetValid) }
        guard now < grant.expiresAt else { return .failure(.expired) }
        return .success(grant)
    }
}
