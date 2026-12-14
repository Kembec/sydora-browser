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
        let library = try TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let saved = try await library.save(syntheticDraft("la clave del proyecto es \(Self.marker)"))
        _ = try await library.search(Self.marker)
        let files = root.allFiles()
        #expect(files.count == 1)
        for (_, data) in files {
            #expect(!contains(data, Self.marker) && !contains(data, "session-") && !contains(data, "es-PE"))
        }
        #expect(try await library.read(saved.id).text.contains(Self.marker))
    }

    @Test func recordFilesArePrivateToTheUser() async throws {
        let root = try TempRoot()
        let library = try TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let saved = try await library.save(syntheticDraft())
        let files = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        let fileMode = try FileManager.default.attributesOfItem(atPath: files.url(for: saved.id).path)[.posixPermissions] as? Int
        let folderMode = try FileManager.default.attributesOfItem(atPath: files.records.path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600 && folderMode == 0o700)
    }

    @Test func errorsNeverCarryTextOrProfile() async throws {
        let root = try TempRoot()
        let tight = LibraryLimits(maxRecordBytes: 300)
        let library = try TranscriptLibrary(scope: scope("Profile 3"), root: root.url, keys: EphemeralKeyProvider(), limits: tight)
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
        let library = try TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let now = Date(timeIntervalSince1970: 10_000_000)
        _ = try await library.save(syntheticDraft("vieja"), now: now.addingTimeInterval(-31 * 86_400))
        let fresh = try await library.save(syntheticDraft("reciente"), now: now.addingTimeInterval(-86_400))
        #expect(try await library.applyRetention(maxAge: 30 * 86_400, now: now) == 1)
        #expect(await library.list().map(\.id) == [fresh.id])
        #expect((await library.search("vieja")).isEmpty)
        #expect(root.allFiles().count == 1)
    }

    @Test func eraseAllRemovesFilesAndKeySoBackupsDoNotOpen() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let library = try TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        let saved = try await library.save(syntheticDraft("borrar todo"))
        let files = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        let backup = try Data(contentsOf: files.url(for: saved.id))
        try await library.eraseAll()
        #expect(root.allFiles().isEmpty)
        #expect((await library.list()).isEmpty)
        #expect(try keys.key(for: scope("Default"), create: false) == nil)

        // A copy restored from a backup meets a new key and stays sealed.
        let fresh = try TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        try backup.write(to: files.url(for: saved.id))
        let reopened = try TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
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
