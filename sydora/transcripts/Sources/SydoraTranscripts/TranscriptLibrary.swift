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
    /// Sealed files that were read but did not open with this profile's key
    /// (damaged, another profile's, renamed): moved aside, never shown.
    public var quarantined = 0
    /// Files that could not be read this time (a transient I/O error): left
    /// in place, not shown, tried again at the next open.
    public var skipped = 0
}

public struct TranscriptSummary: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let createdAt: Date
    public let language: String?
    public let state: TranscriptState
}

/// One profile's transcript library. An actor with an async initializer:
/// opening (reading and decrypting every record), encoding and disk writes
/// never run on the caller's thread, the main thread included.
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
    private var erased = false

    /// Opens (creating if needed) the library of `scope` under `root`.
    /// A private window's scope is refused: by default it stores nothing.
    public init(scope: ProfileScope, root: URL, keys: LibraryKeyProvider,
                limits: LibraryLimits = LibraryLimits(), writer: StagingWriter = POSIXStagingWriter()) async throws {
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
            guard let data = try? Data(contentsOf: entry.url) else {
                report.skipped += 1
                continue
            }
            guard let transcript = try? cipher.open(data, id: entry.id) else {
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
        try ensureOpen()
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
        try ensureOpen()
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
        try ensureOpen()
        guard summaries[id] != nil else { throw LibraryError.notFound }
        try files.remove(id)
        forget(id)
    }

    /// Deletes what is older than `maxAge`, quarantined files included;
    /// returns how many transcripts.
    @discardableResult
    public func applyRetention(maxAge: TimeInterval, now: Date = Date()) throws -> Int {
        try ensureOpen()
        let expired = summaries.values.filter { now.timeIntervalSince($0.createdAt) > maxAge }.map(\.id)
        for id in expired { try delete(id) }
        _ = files.removeQuarantined(before: now.addingTimeInterval(-maxAge))
        return expired.count
    }

    /// Deletes this profile's key, then every file of its library. The key
    /// goes first: if that fails nothing changed; once it is gone, no copy
    /// of the files opens again. The library is closed afterwards: open a
    /// new one to start over (it makes a new key).
    public func eraseAll() throws {
        try ensureOpen()
        try keys.deleteKey(for: scope)
        erased = true
        summaries.removeAll()
        sizes.removeAll()
        index.removeAll()
        try files.removeAll()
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

    private func ensureOpen() throws {
        guard !erased else { throw LibraryError.libraryClosed }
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
