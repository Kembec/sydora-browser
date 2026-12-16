import Foundation
import Testing
@testable import SydoraTranscripts

@Suite struct RoundtripTests {
    @Test func savedTranscriptReadsBackWithItsTiming() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let draft = syntheticDraft()
        let saved = try await library.save(draft)
        let back = try await library.read(saved.id)
        #expect(back == saved)
        #expect(back.segments == draft.segments && back.language == "es-PE" && back.state == .complete)
        #expect(back.segments[0].words.count == draft.text.split(separator: " ").count)
    }

    @Test func partialStateIsKeptAndListed() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let saved = try await library.save(syntheticDraft("cortado a la mitad", state: .partial))
        #expect(try await library.read(saved.id).state == .partial)
        #expect(await library.list().map(\.state) == [.partial])
    }

    @Test func searchIgnoresCaseAndAccentsAndMatchesPrefixes() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let a = try await library.save(syntheticDraft("Reunión de diseño del índice"))
        _ = try await library.save(syntheticDraft("Notas de la llamada con soporte"))
        #expect(await library.search("REUNION indi").map(\.id) == [a.id])
        #expect(await library.search("diseño").map(\.id) == [a.id])
        #expect(await library.search("inexistente").isEmpty)
        #expect(await library.search("   ").isEmpty)
    }

    @Test func listIsNewestFirst() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let old = try await library.save(syntheticDraft("primera"), now: Date(timeIntervalSince1970: 1_000))
        let new = try await library.save(syntheticDraft("segunda"), now: Date(timeIntervalSince1970: 2_000))
        #expect(await library.list().map(\.id) == [new.id, old.id])
    }

    @Test func exportNeedsAnExplicitSelection() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let a = try await library.save(syntheticDraft("exportar esta"))
        _ = try await library.save(syntheticDraft("esta no"))
        await #expect(throws: LibraryError.emptySelection) { try await library.export([], as: .plainText) }
        let text = try await library.export([a.id, a.id], as: .plainText)
        #expect(contains(text, "exportar esta") && !contains(text, "esta no"))
        let json = try await library.export([a.id], as: .json)
        #expect(contains(json, "exportar esta") && !contains(json, "Default"), "export never names the profile")
        await #expect(throws: LibraryError.notFound) { try await library.export([UUID()], as: .json) }
    }

    @Test func deleteRemovesFileIndexAndListing() async throws {
        let root = try TempRoot()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider())
        let saved = try await library.save(syntheticDraft("borrar esto"))
        try await library.delete(saved.id)
        #expect(await library.list().isEmpty)
        #expect((await library.search("borrar")).isEmpty)
        await #expect(throws: LibraryError.notFound) { try await library.read(saved.id) }
        await #expect(throws: LibraryError.notFound) { try await library.delete(saved.id) }
        #expect(root.allFiles().isEmpty, "no file of the deleted record is left")
    }
}
