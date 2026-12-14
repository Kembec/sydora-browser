import Darwin
import Foundation

/// Writes the bytes of a new file and flushes them to disk. Injected so a
/// test can fail it halfway (a full disk) and check nothing else changed.
public protocol StagingWriter: Sendable {
    func write(_ data: Data, to url: URL) throws
}

/// The real writer: create, write everything, fsync, close. Private to the
/// user (0600). A full disk is reported as `diskFull`.
public struct POSIXStagingWriter: StagingWriter {
    public init() {}

    public func write(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RecordFiles.error(errno) }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw RecordFiles.error(errno)
                }
                offset += n
            }
        }
        guard RecordFiles.flush(fd) else { throw RecordFiles.error(errno) }
    }
}

/// The library's folder layout for one profile:
/// `<root>/<profile digest>/records/<id>.sydt` holds sealed records;
/// `staging/` holds writes in progress; `quarantine/` the sealed files that
/// did not open. No other file is written: there is no index on disk.
struct RecordFiles: Sendable {
    static let recordExtension = "sydt"

    let profileFolder: URL
    var records: URL { profileFolder.appendingPathComponent("records", isDirectory: true) }
    var staging: URL { profileFolder.appendingPathComponent("staging", isDirectory: true) }
    var quarantine: URL { profileFolder.appendingPathComponent("quarantine", isDirectory: true) }

    init(root: URL, profileDigest: String) {
        profileFolder = root.appendingPathComponent(profileDigest, isDirectory: true)
    }

    /// Creates the folders, private to the user, and keeps the profile's
    /// folder out of Time Machine: the key lives in the login keychain, which
    /// is backed up, and a backup must never hold the key and the records
    /// together (erasing deletes both here; a backup would bring both back).
    func prepare() throws {
        try LibraryError.scrubbing {
            for folder in [profileFolder, records, staging, quarantine] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var folder = profileFolder
            try folder.setResourceValues(values)
        }
    }

    var isExcludedFromBackup: Bool {
        (try? profileFolder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true
    }

    func url(for id: UUID) -> URL {
        records.appendingPathComponent("\(id.uuidString).\(RecordFiles.recordExtension)")
    }

    /// Stage, flush, then rename over the final name (atomic on one volume)
    /// and flush the folder: a cut at any point leaves either the old state
    /// or the new one, plus at most a stray file in `staging/`.
    func commit(_ sealed: Data, id: UUID, writer: StagingWriter) throws {
        let staged = staging.appendingPathComponent("\(id.uuidString).\(UUID().uuidString).partial")
        do {
            try writer.write(sealed, to: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw LibraryError.scrubbed(error)
        }
        guard rename(staged.path, url(for: id).path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: staged)
            throw RecordFiles.error(code)
        }
        syncFolder(records)
    }

    /// Writes left by an interrupted save: removed, never read.
    func discardStaged() -> Int {
        let leftovers = (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
        var removed = 0
        for file in leftovers where (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        return removed
    }

    /// Record files with a valid record name, and the size of each.
    func listRecords() throws -> [(id: UUID, url: URL, bytes: Int)] {
        let files = try LibraryError.scrubbing {
            try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: [.fileSizeKey])
        }
        return files.compactMap { url in
            guard url.pathExtension == RecordFiles.recordExtension,
                  let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return nil }
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return (id, url, bytes)
        }
    }

    /// Never deletes: a file that cannot be moved stays where it is (and is
    /// tried again at the next open), still sealed.
    func moveToQuarantine(_ url: URL) {
        let target = quarantine.appendingPathComponent(url.lastPathComponent + "." + UUID().uuidString)
        try? FileManager.default.moveItem(at: url, to: target)
    }

    /// Quarantined files last written before `cutoff`. A quarantined file
    /// does not open, so its own date is unknown: the write date (a move
    /// keeps it) stands in for it. Returns how many were removed.
    func removeQuarantined(before cutoff: Date) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: quarantine, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var removed = 0
        for url in files {
            guard let written = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  written < cutoff, unlink(url.path) == 0 else { continue }
            removed += 1
        }
        if removed > 0 { syncFolder(quarantine) }
        return removed
    }

    func remove(_ id: UUID) throws {
        guard unlink(url(for: id).path) == 0 else {
            throw errno == ENOENT ? LibraryError.notFound : RecordFiles.error(errno)
        }
        syncFolder(records)
    }

    func removeAll() throws {
        guard FileManager.default.fileExists(atPath: profileFolder.path) else { return }
        try LibraryError.scrubbing { try FileManager.default.removeItem(at: profileFolder) }
    }

    private func syncFolder(_ folder: URL) {
        let fd = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = RecordFiles.flush(fd)
        close(fd)
    }

    /// To the medium, not only to the drive's cache (F_FULLFSYNC), so a
    /// power cut after a save does not lose it; fsync where the file system
    /// does not support it.
    static func flush(_ fd: Int32) -> Bool {
        fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0
    }

    static func error(_ code: Int32) -> LibraryError {
        code == ENOSPC || code == EDQUOT ? .diskFull : .io(code)
    }
}
