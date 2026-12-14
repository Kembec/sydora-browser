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
        guard fsync(fd) == 0 else { throw RecordFiles.error(errno) }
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

    func prepare() throws {
        for folder in [profileFolder, records, staging, quarantine] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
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
            throw error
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
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: [.fileSizeKey])
        return files.compactMap { url in
            guard url.pathExtension == RecordFiles.recordExtension,
                  let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return nil }
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return (id, url, bytes)
        }
    }

    func moveToQuarantine(_ url: URL) {
        let target = quarantine.appendingPathComponent(url.lastPathComponent + "." + UUID().uuidString)
        if (try? FileManager.default.moveItem(at: url, to: target)) == nil {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func remove(_ id: UUID) throws {
        guard unlink(url(for: id).path) == 0 else {
            throw errno == ENOENT ? LibraryError.notFound : RecordFiles.error(errno)
        }
        syncFolder(records)
    }

    func removeAll() throws {
        do {
            try FileManager.default.removeItem(at: profileFolder)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    private func syncFolder(_ folder: URL) {
        let fd = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        fsync(fd)
        close(fd)
    }

    static func error(_ code: Int32) -> LibraryError {
        code == ENOSPC || code == EDQUOT ? .diskFull : .io(code)
    }
}
