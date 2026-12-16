import CryptoKit
import Foundation

/// AES-GCM sealing of one record. The additional data binds a sealed file
/// to its profile and its record id, so a file copied into another
/// profile's folder, or renamed to another record, does not open.
struct RecordCipher: Sendable {
    static let magic = Data("SYDT".utf8)
    static let version: UInt8 = 1

    private let key: SymmetricKey
    private let profileDigest: String

    init(profileKey: SymmetricKey, profileDigest: String) {
        // A subkey for records, so the profile key can serve other uses later
        // without two uses sharing one key.
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: profileKey,
                                     salt: Data("sydora.transcripts.v1".utf8),
                                     info: Data("record".utf8), outputByteCount: 32)
        self.profileDigest = profileDigest
    }

    func seal(_ transcript: Transcript) throws -> Data {
        let plain = try RecordCoding.encoder.encode(transcript)
        let box = try AES.GCM.seal(plain, using: key, authenticating: aad(transcript.id))
        guard let combined = box.combined else { throw LibraryError.unreadable }
        var out = RecordCipher.magic
        out.append(RecordCipher.version)
        out.append(combined)
        return out
    }

    func open(_ data: Data, id: UUID) throws -> Transcript {
        let header = RecordCipher.magic.count + 1
        guard data.count > header, data.prefix(RecordCipher.magic.count) == RecordCipher.magic,
              data[data.startIndex + RecordCipher.magic.count] == RecordCipher.version else {
            throw LibraryError.unreadable
        }
        do {
            let box = try AES.GCM.SealedBox(combined: data.dropFirst(header))
            let plain = try AES.GCM.open(box, using: key, authenticating: aad(id))
            let transcript = try RecordCoding.decoder.decode(Transcript.self, from: plain)
            guard transcript.id == id else { throw LibraryError.unreadable }
            return transcript
        } catch {
            throw LibraryError.unreadable
        }
    }

    private func aad(_ id: UUID) -> Data {
        Data("SYDT1|\(profileDigest)|\(id.uuidString)".utf8)
    }
}

enum RecordCoding {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let decoder = JSONDecoder()
}
