import CryptoKit
import Foundation
import Testing
@testable import SydoraTranscripts

enum SymmetricKeyFixture {
    static let key = SymmetricKey(data: Data(repeating: 7, count: 32))
}

@Suite struct ProtectionTests {
    static let marker = "zafiro-mandarina-4471"

    @Test func noPlaintextInAnyFileOnDisk() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let saved = try await library.save(syntheticDraft("la clave del proyecto es \(Self.marker)"))
        _ = await library.search(Self.marker)
        let files = root.allFiles()
        #expect(files.count == 1)
        for (_, data) in files {
            #expect(!contains(data, Self.marker) && !contains(data, "session-") && !contains(data, "es-PE"))
        }
        #expect(try await library.read(saved.id).text.contains(Self.marker))
    }

    @Test func recordFilesArePrivateToTheUser() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let saved = try await library.save(syntheticDraft())
        let files = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        let fileMode = try FileManager.default.attributesOfItem(atPath: files.url(for: saved.id).path)[.posixPermissions] as? Int
        let folderMode = try FileManager.default.attributesOfItem(atPath: files.records.path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600 && folderMode == 0o700)
    }

    @Test func errorsNeverCarryTextOrProfile() async throws {
        let root = try TempRoot()
        let tight = LibraryLimits(maxRecordBytes: 300)
        let library = try await TranscriptLibrary(scope: scope("Profile 3"), root: root.url, keys: EphemeralKeyProvider(), limits: tight)
        do {
            try await library.save(syntheticDraft(String(repeating: "\(Self.marker) ", count: 20)))
            Issue.record("expected recordTooLarge")
        } catch {
            let text = "\(error) \(String(describing: error)) \((error as? LibraryError)?.description ?? "")"
            #expect(!text.contains(Self.marker) && !text.contains("Profile 3"))
        }
    }

    @Test func retentionDeletesOnlyWhatExpired() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let now = Date(timeIntervalSince1970: 10_000_000)
        _ = try await library.save(syntheticDraft("vieja"), now: now.addingTimeInterval(-31 * 86_400))
        let fresh = try await library.save(syntheticDraft("reciente"), now: now.addingTimeInterval(-86_400))
        #expect(try await library.applyRetention(maxAge: 30 * 86_400, now: now) == 1)
        #expect(await library.list().map(\.id) == [fresh.id])
        #expect((await library.search("vieja")).isEmpty)
        #expect(root.allFiles().count == 1)
    }

    /// A quarantined record is auxiliary data too: retention removes it once
    /// it is older than the limit, and keeps a recent one.
    @Test func retentionAlsoRemovesExpiredQuarantine() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        let old = try await library.save(syntheticDraft("cuarentena vieja"))
        let recent = try await library.save(syntheticDraft("cuarentena reciente"))
        let files = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        let now = Date()
        for (saved, age) in [(old, -31.0 * 86_400), (recent, -86_400.0)] {
            let url = files.url(for: saved.id)
            let sealed = try Data(contentsOf: url)
            try sealed.prefix(sealed.count - 7).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(age)], ofItemAtPath: url.path)
        }
        let reopened = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        #expect(reopened.recovery.quarantined == 2)
        #expect(try await reopened.applyRetention(maxAge: 30 * 86_400, now: now) == 0)
        let left = try FileManager.default.contentsOfDirectory(atPath: files.quarantine.path)
        #expect(left.count == 1 && left[0].hasPrefix(recent.id.uuidString))
    }

    @Test func eraseAllRemovesFilesAndKeySoBackupsDoNotOpen() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        let saved = try await library.save(syntheticDraft("borrar todo"))
        let files = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        let backup = try Data(contentsOf: files.url(for: saved.id))
        try await library.eraseAll()
        #expect(root.allFiles().isEmpty)
        #expect((await library.list()).isEmpty)
        #expect(try keys.key(for: scope("Default"), create: false) == nil)

        // A copy restored from a backup meets a new key and stays sealed.
        let fresh = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        try backup.write(to: files.url(for: saved.id))
        let reopened = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        #expect(await fresh.list().isEmpty)
        #expect(reopened.recovery.quarantined == 1)
        #expect((await reopened.list()).isEmpty)
    }

    /// The library makes no request of its own: none of its sources uses a
    /// network API, a logger or a print.
    @Test func sourcesUseNoNetworkNorLogging() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SydoraTranscripts")
        let forbidden = ["URLSession", "URLRequest", "NWConnection", "Network", "CFSocket", "socket(", "os_log",
                         "Logger(", "NSLog", "print(", "dump(", "FileHandle.standard"]
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        #expect(files.count >= 7)
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8)
            for token in forbidden {
                #expect(!code.contains(token), "\(file.lastPathComponent) uses \(token)")
            }
        }
    }

    /// Opt-in, never in CI: uses a throwaway keychain service, then deletes it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SYDORA_KEYCHAIN_TEST"] == "1"))
    func keychainKeysRoundtripAndDelete() throws {
        let provider = KeychainKeyProvider(service: "com.example.sydora.transcripts-test.\(UUID().uuidString)")
        let profile = scope("Default")
        defer { try? provider.deleteKey(for: profile) }
        #expect(try provider.key(for: profile, create: false) == nil)
        let made = try #require(try provider.key(for: profile, create: true))
        let again = try #require(try provider.key(for: profile, create: false))
        #expect(made.withUnsafeBytes { Data($0) } == again.withUnsafeBytes { Data($0) })
        try provider.deleteKey(for: profile)
        #expect(try provider.key(for: profile, create: false) == nil)
    }
}

@Suite struct ReviewFixTests {
    @Test func afterEraseTheLibraryIsClosedAndANewOneStartsClean() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        _ = try await library.save(syntheticDraft("antes de borrar"))
        try await library.eraseAll()
        await #expect(throws: LibraryError.libraryClosed) { try await library.save(syntheticDraft("después")) }
        await #expect(throws: LibraryError.libraryClosed) { try await library.eraseAll() }
        let fresh = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        let saved = try await fresh.save(syntheticDraft("nueva"))
        #expect(try await fresh.read(saved.id).text == "nueva")
    }

    /// The key goes first: a keychain failure leaves the library untouched.
    @Test func aKeyThatCannotBeDeletedLeavesEverythingAsItWas() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: UndeletableKeys())
        let saved = try await library.save(syntheticDraft("se queda"))
        await #expect(throws: LibraryError.keyUnavailable) { try await library.eraseAll() }
        #expect(try await library.read(saved.id).text == "se queda")
        #expect(await library.list().count == 1)
    }

    @Test func theProfileFolderIsExcludedFromBackups() async throws {
        let root = try TempRoot()
        _ = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        #expect(RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default"))).isExcludedFromBackup)
    }

    /// A record that cannot be read right now is skipped, not quarantined:
    /// once readable again it comes back.
    @Test func aTransientReadFailureDoesNotQuarantineAGoodRecord() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let saved = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
            .save(syntheticDraft("sigue sana"))
        let path = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default"))).url(for: saved.id).path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        let blocked = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        #expect(blocked.recovery.skipped == 1 && blocked.recovery.quarantined == 0)
        #expect(FileManager.default.fileExists(atPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let back = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        #expect(try await back.read(saved.id).text == "sigue sana")
    }

    @Test func fileSystemErrorsComeOutWithoutPaths() async throws {
        let root = try TempRoot()
        let blocker = root.url.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocker)
        do {
            _ = try await TranscriptLibrary(scope: scope("Default"), root: blocker, keys: EphemeralKeyProvider())
            Issue.record("expected an error")
        } catch let error as LibraryError {
            #expect(!"\(error)".contains("/") && !"\(error)".contains("not-a-folder"))
        } catch {
            Issue.record("a non-library error escaped: \(type(of: error))")
        }
    }
}

final class UndeletableKeys: LibraryKeyProvider, @unchecked Sendable {
    private let inner = EphemeralKeyProvider()
    func key(for profile: ProfileScope, create: Bool) throws -> SymmetricKey? { try inner.key(for: profile, create: create) }
    func deleteKey(for profile: ProfileScope) throws { throw LibraryError.keyUnavailable }
}
