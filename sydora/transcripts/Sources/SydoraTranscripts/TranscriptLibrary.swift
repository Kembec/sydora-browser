import Foundation

/// Bounds of one profile's library. Defaults fit hours of speech per record
/// and keep the in-memory index small.
public struct LibraryLimits: Sendable {
    public var maxRecordBytes: Int
    public var maxRecords: Int
    public var maxTotalBytes: Int

    public init(maxRecordBytes: Int = 4 << 20, maxRecords: Int = 5_000, maxTotalBytes: Int = 512 << 20) {
        self.maxRecordBytes = maxRecordBytes
        self.maxRecords = maxRecords
        self.maxTotalBytes = maxTotalBytes
    }
}

/// What opening the library found and repaired. Counts only: no ids, no text.
public struct RecoveryReport: Sendable, Equatable {
    /// Writes cut before they finished, discarded from `staging/`.
    public var discardedPartialWrites = 0
    /// Sealed files that did not open with this profile's key (damaged,
    /// another profile's, renamed): moved aside, never shown.
    public var quarantined = 0
}

public struct TranscriptSummary: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let createdAt: Date
    public let language: String?
    public let state: TranscriptState
}

/// One profile's transcript library. An actor: decryption, encoding and
/// disk writes never run on the main thread.
public actor TranscriptLibrary {
    public nonisolated let recovery: RecoveryReport
    private let scope: ProfileScope
    private let keys: LibraryKeyProvider
    private let files: RecordFiles
    private let cipher: RecordCipher
    private let limits: LibraryLimits
    private let writer: StagingWriter
    private var summaries: [UUID: TranscriptSummary]
    private var sizes: [UUID: Int]
    private var index: SearchIndex

    /// Opens (creating if needed) the library of `scope` under `root`.
    /// A private window's scope is refused: by default it stores nothing.
    public init(scope: ProfileScope, root: URL, keys: LibraryKeyProvider,
                limits: LibraryLimits = LibraryLimits(), writer: StagingWriter = POSIXStagingWriter()) throws {
        guard !scope.isPrivate else { throw LibraryError.privateScopeNotStored }
        guard let key = try keys.key(for: scope, create: true) else { throw LibraryError.keyUnavailable }
        let digest = ProfileDigest.of(scope)
        let files = RecordFiles(root: root, profileDigest: digest)
        try files.prepare()
        let cipher = RecordCipher(profileKey: key, profileDigest: digest)

        var report = RecoveryReport()
        report.discardedPartialWrites = files.discardStaged()
        var summaries: [UUID: TranscriptSummary] = [:]
        var sizes: [UUID: Int] = [:]
        var index = SearchIndex()
        for entry in try files.listRecords() {
            guard let data = try? Data(contentsOf: entry.url), let transcript = try? cipher.open(data, id: entry.id) else {
                files.moveToQuarantine(entry.url)
                report.quarantined += 1
                continue
            }
            summaries[entry.id] = TranscriptLibrary.summary(transcript)
            sizes[entry.id] = entry.bytes
            index.insert(transcript)
        }

        self.scope = scope
        self.keys = keys
        self.files = files
        self.cipher = cipher
        self.limits = limits
        self.writer = writer
        self.summaries = summaries
        self.sizes = sizes
        self.index = index
        self.recovery = report
    }

    @discardableResult
    public func save(_ draft: TranscriptDraft, now: Date = Date()) throws -> Transcript {
        try DraftValidation.check(draft)
        guard summaries.count < limits.maxRecords else { throw LibraryError.libraryFull(limit: limits.maxRecords) }
        let transcript = Transcript(id: UUID(), profile: scope.profile, createdAt: now, draft: draft)
        let sealed = try cipher.seal(transcript)
        guard sealed.count <= limits.maxRecordBytes else { throw LibraryError.recordTooLarge(limit: limits.maxRecordBytes) }
        guard totalBytes + sealed.count <= limits.maxTotalBytes else {
            throw LibraryError.libraryFull(limit: limits.maxTotalBytes)
        }
        try files.commit(sealed, id: transcript.id, writer: writer)
        summaries[transcript.id] = TranscriptLibrary.summary(transcript)
        sizes[transcript.id] = sealed.count
        index.insert(transcript)
        return transcript
    }

    /// Newest first.
    public func list() -> [TranscriptSummary] {
        summaries.values.sorted { $0.createdAt > $1.createdAt }
    }

    public func read(_ id: UUID) throws -> Transcript {
        guard summaries[id] != nil else { throw LibraryError.notFound }
        let data: Data
        do {
            data = try Data(contentsOf: files.url(for: id))
        } catch {
            throw LibraryError.unreadable
        }
        return try cipher.open(data, id: id)
    }

    /// Newest first; only this profile's transcripts.
    public func search(_ query: String) -> [TranscriptSummary] {
        index.matches(query).compactMap { summaries[$0] }.sorted { $0.createdAt > $1.createdAt }
    }

    public func delete(_ id: UUID) throws {
        guard summaries[id] != nil else { throw LibraryError.notFound }
        try files.remove(id)
        forget(id)
    }

    /// Deletes what is older than `maxAge`; returns how many.
    @discardableResult
    public func applyRetention(maxAge: TimeInterval, now: Date = Date()) throws -> Int {
        let expired = summaries.values.filter { now.timeIntervalSince($0.createdAt) > maxAge }.map(\.id)
        for id in expired { try delete(id) }
        return expired.count
    }

    /// Removes every file of this profile's library and its key: copies of
    /// the files that survive elsewhere (a backup) no longer open.
    public func eraseAll() throws {
        try files.removeAll()
        try keys.deleteKey(for: scope)
        summaries.removeAll()
        sizes.removeAll()
        index.removeAll()
    }

    /// Plaintext of the transcripts the user picked, nothing else. There is
    /// no "export everything": an empty selection is refused.
    public func export(_ ids: [UUID], as format: ExportFormat) throws -> Data {
        var seen: Set<UUID> = []
        let unique = ids.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { throw LibraryError.emptySelection }
        let transcripts = try unique.map { try read($0) }
        return try TranscriptExport.render(transcripts, as: format)
    }

    private var totalBytes: Int { sizes.values.reduce(0, +) }

    private func forget(_ id: UUID) {
        summaries[id] = nil
        sizes[id] = nil
        index.remove(id)
    }

    private static func summary(_ t: Transcript) -> TranscriptSummary {
        TranscriptSummary(id: t.id, createdAt: t.createdAt, language: t.language, state: t.state)
    }
}
