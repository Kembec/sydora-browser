import Foundation
import Testing
@testable import SydoraTranscripts

@Suite struct RecoveryTests {
    @Test func restartKeepsTranscriptsAndSearch() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let saved = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
            .save(syntheticDraft("sobrevive al reinicio"))
        let reopened = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        #expect(try await reopened.read(saved.id) == saved)
        #expect(await reopened.search("reinicio").map(\.id) == [saved.id])
        #expect(reopened.recovery == RecoveryReport())
    }

    @Test func aWriteCutHalfwayLeavesThePreviousStateIntact() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let first = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
            .save(syntheticDraft("ya guardada"))
        let killed = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys, writer: KilledWriter())
        await #expect(throws: LibraryError.io(-1)) { try await killed.save(syntheticDraft("nunca llega")) }
        #expect(await killed.list().map(\.id) == [first.id], "the failed save is not listed")

        // A process killed before its cleanup leaves the staged half on disk.
        let files = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        try Data("half".utf8).write(to: files.staging.appendingPathComponent("x.partial"))

        let reopened = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        #expect(reopened.recovery.discardedPartialWrites == 1)
        #expect(await reopened.list().map(\.id) == [first.id])
        #expect(try await reopened.read(first.id).text == "ya guardada")
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.staging.path).isEmpty)
    }

    @Test func aTruncatedRecordIsQuarantinedNotShownAndDoesNotStopTheRest() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        let good = try await library.save(syntheticDraft("intacta"))
        let bad = try await library.save(syntheticDraft("dañada"))
        let files = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        let sealed = try Data(contentsOf: files.url(for: bad.id))
        try sealed.prefix(sealed.count - 7).write(to: files.url(for: bad.id))

        let reopened = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
        #expect(reopened.recovery.quarantined == 1)
        #expect(await reopened.list().map(\.id) == [good.id])
        #expect(await reopened.search("dañada").isEmpty)
    }

    @Test func fullDiskFailsCleanlyAndKeepsWhatWasThere() async throws {
        let root = try TempRoot()
        let keys = EphemeralKeyProvider()
        let first = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys)
            .save(syntheticDraft("anterior"))
        let full = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: keys, writer: FullDiskWriter())
        await #expect(throws: LibraryError.diskFull) { try await full.save(syntheticDraft("no cabe")) }
        #expect(await full.list().map(\.id) == [first.id])
        #expect((await full.search("cabe")).isEmpty)
        let files = RecordFiles(root: root.url, profileDigest: ProfileDigest.of(scope("Default")))
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.staging.path).isEmpty, "the half write is removed")
        #expect(try await full.read(first.id).text == "anterior")
    }

    @Test func fullDiskAndQuotaErrnoMapToDiskFull() {
        #expect(RecordFiles.error(ENOSPC) == .diskFull)
        #expect(RecordFiles.error(EDQUOT) == .diskFull)
        #expect(RecordFiles.error(EACCES) == .io(EACCES))
    }

    @Test func storageIsBounded() async throws {
        let root = try TempRoot()
        let tight = LibraryLimits(maxRecordBytes: 2_000, maxRecords: 2, maxTotalBytes: 3_000)
        let library = try await TranscriptLibrary(scope: scope("Default"), root: root.url, keys: EphemeralKeyProvider(), limits: tight)
        await #expect(throws: LibraryError.recordTooLarge(limit: 2_000)) {
            try await library.save(syntheticDraft(String(repeating: "palabra ", count: 400)))
        }
        _ = try await library.save(TranscriptDraft(session: "s1", text: "uno"))
        _ = try await library.save(TranscriptDraft(session: "s2", text: "dos"))
        await #expect(throws: LibraryError.libraryFull(limit: 2)) {
            try await library.save(TranscriptDraft(session: "s3", text: "tres"))
        }
        let bytes = LibraryLimits(maxRecordBytes: 2_000, maxRecords: 100, maxTotalBytes: 600)
        let byTotal = try await TranscriptLibrary(scope: scope("Profile 2"), root: root.url, keys: EphemeralKeyProvider(), limits: bytes)
        _ = try await byTotal.save(TranscriptDraft(session: "s1", text: String(repeating: "a", count: 200)))
        await #expect(throws: LibraryError.libraryFull(limit: 600)) {
            try await byTotal.save(TranscriptDraft(session: "s2", text: String(repeating: "b", count: 200)))
        }
        #expect(await byTotal.list().count == 1)
    }
}
