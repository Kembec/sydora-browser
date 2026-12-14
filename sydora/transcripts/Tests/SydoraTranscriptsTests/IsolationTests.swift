import Foundation
import Testing
@testable import SydoraTranscripts

@Suite struct IsolationTests {
    @Test func aProfileNeverSeesAnotherProfilesTranscripts() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let work = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        let home = try await TranscriptLibrary(scope: scope("Profile 2"), root: root.url, keys: keys)
        let secret = try await work.save(syntheticDraft("presupuesto confidencial"))
        #expect(await home.list().isEmpty)
        #expect((await home.search("presupuesto")).isEmpty)
        await #expect(throws: LibraryError.notFound) { try await home.read(secret.id) }
        await #expect(throws: LibraryError.notFound) { try await home.export([secret.id], as: .plainText) }
        await #expect(throws: LibraryError.notFound) { try await home.delete(secret.id) }
        #expect(try await work.read(secret.id).text == "presupuesto confidencial")
    }

    @Test func aRecordCopiedIntoAnotherProfileDoesNotOpenThere() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let work = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        let saved = try await work.save(syntheticDraft("solo del perfil de trabajo"))
        _ = try await TranscriptLibrary(scope: scope("Profile 2"), root: root.url, keys: keys)
        let from = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        let into = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Profile 2")))
        try FileManager.default.copyItem(at: from.url(for: saved.id), to: into.url(for: saved.id))

        let home = try await TranscriptLibrary(scope: scope("Profile 2"), root: root.url, keys: keys)
        #expect(home.recovery.quarantined == 1)
        #expect(await home.list().isEmpty)
    }

    @Test func theSameKeyDoesNotOpenAFileMovedToAnotherProfileOrRenamed() throws {
        let key = SymmetricKeyFixture.key
        let a = RecordCipher(profileKey: key, profileDigest: "aaaa")
        let b = RecordCipher(profileKey: key, profileDigest: "bbbb")
        let t = Transcript(id: UUID(), profile: "Default", createdAt: Date(), draft: syntheticDraft())
        let sealed = try a.seal(t)
        #expect(try a.open(sealed, id: t.id) == t)
        #expect(throws: LibraryError.unreadable) { try b.open(sealed, id: t.id) }
        #expect(throws: LibraryError.unreadable) { try a.open(sealed, id: UUID()) }
        var flipped = sealed
        flipped[flipped.count - 1] ^= 0x01
        #expect(throws: LibraryError.unreadable) { try a.open(flipped, id: t.id) }
    }

    @Test func privateWindowsStoreNothingByDefault() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        await #expect(throws: LibraryError.privateScopeNotStored) {
            _ = try await TranscriptLibrary(scope: scope("Default", isPrivate: true), root: root.url, keys: keys)
        }
        #expect(root.allFiles().isEmpty)
        #expect(try keys.key(for: scope("Default"), create: false) == nil, "no key is made for a private window")
    }

    @Test func profileNamesThatCouldEscapeTheFolderAreRefused() {
        for name in ["", "..", ".", "../Default", "a/b", "Default\0", String(repeating: "x", count: 65)] {
            #expect(throws: LibraryError.invalidProfile) { _ = try ProfileScope(profile: name) }
        }
        #expect((try? ProfileScope(profile: "Profile 2")) != nil)
    }

    @Test func profileNamesDoNotReachTheDisk() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Profile 7"), root: root.url, keys: EphemeralKeyProvider())
        _ = try await library.save(syntheticDraft())
        let paths = FileManager.default.subpaths(atPath: root.url.path) ?? []
        #expect(!paths.isEmpty && paths.allSatisfy { !$0.contains("Profile") })
    }

    @Test func contentOutsideTheContractIsRefused() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let refused: [TranscriptDraft] = [
            TranscriptDraft(session: "s", text: ""),
            TranscriptDraft(session: "https://intranet.example.com/meeting?token=abc", text: "hola"),
            TranscriptDraft(session: "intranet.example.com/x?token=abc", text: "hola"),
            TranscriptDraft(session: "user@example.com", text: "hola"),
            TranscriptDraft(session: "s", text: "hola", language: "es/../../x"),
            TranscriptDraft(session: "s", text: "hola", segments: [Segment(span: TimedText(start: 2, end: 1, text: "x"))]),
            TranscriptDraft(session: "s", text: "hola", segments: [Segment(span: TimedText(start: 0, end: .infinity, text: "x"))]),
            TranscriptDraft(session: "s", text: "hola", segments: [
                Segment(span: TimedText(start: 0, end: 1, text: "x"), words: [TimedText(start: 0.5, end: 3, text: "x")]),
            ]),
        ]
        for draft in refused {
            await #expect(throws: LibraryError.self) { try await library.save(draft) }
        }
        #expect(await library.list().isEmpty && root.allFiles().isEmpty)
    }
}
