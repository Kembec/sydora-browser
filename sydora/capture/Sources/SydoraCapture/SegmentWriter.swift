import CryptoKit
import Darwin
import Foundation

/// Free space of the volume that holds a path; injectable so a full disk is testable.
public struct StorageProbe: Sendable {
    public var availableBytes: @Sendable (URL) -> Int64

    public init(availableBytes: @escaping @Sendable (URL) -> Int64) {
        self.availableBytes = availableBytes
    }

    public static let system = StorageProbe { url in
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }
}

/// Writes Int16 mono PCM into bounded temporary segments (0600) and hashes
/// each one as it goes. At most one file descriptor is open.
final class SegmentWriter {
    let directory: URL
    private let framesPerSegment: Int
    private let maxSegments: Int
    private let minimumFreeBytes: Int64
    private let probe: StorageProbe
    private(set) var segments: [SegmentInfo] = []
    private var descriptor: Int32 = -1
    private var hasher = SHA256()
    private var frames = 0

    var isOpen: Bool { descriptor >= 0 }
    var totalFrames: Int { segments.reduce(0) { $0 + $1.frames } + frames }

    init(directory: URL, framesPerSegment: Int, maxSegments: Int,
         minimumFreeBytes: Int64, probe: StorageProbe) {
        self.directory = directory
        self.framesPerSegment = framesPerSegment
        self.maxSegments = maxSegments
        self.minimumFreeBytes = minimumFreeBytes
        self.probe = probe
    }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    func checkStorage() throws {
        guard probe.availableBytes(directory) >= minimumFreeBytes else {
            throw CaptureError.insufficientStorage
        }
    }

    /// Returns false once the segment limit is reached and the rest was not written.
    func append(_ samples: [Int16]) throws -> Bool {
        var offset = 0
        while offset < samples.count {
            if !isOpen {
                guard segments.count < maxSegments else { return false }
                try openSegment()
            }
            let take = min(framesPerSegment - frames, samples.count - offset)
            try write(Array(samples[offset..<(offset + take)]))
            offset += take
            if frames == framesPerSegment { try closeSegment() }
        }
        return true
    }

    func close() throws { if isOpen { try closeSegment() } }

    /// Releases the descriptor without finalizing (error path); the partial
    /// segment is still recorded so the manifest shows what is on disk.
    func abandon() {
        if isOpen { try? closeSegment() }
    }

    private func openSegment() throws {
        try checkStorage()
        let name = String(format: "segment-%04d.pcm", segments.count + 1)
        let path = directory.appendingPathComponent(name).path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw Self.error(errno) }
        fchmod(fd, 0o600)
        descriptor = fd
        hasher = SHA256()
        frames = 0
    }

    private func write(_ samples: [Int16]) throws {
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        var written = 0
        try data.withUnsafeBytes { raw in
            while written < raw.count {
                let count = Darwin.write(descriptor, raw.baseAddress! + written, raw.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw Self.error(errno)
                }
                written += count
            }
        }
        hasher.update(data: data)
        frames += samples.count
    }

    private func closeSegment() throws {
        let name = String(format: "segment-%04d.pcm", segments.count + 1)
        let info = SegmentInfo(name: name, frames: frames, bytes: frames * 2,
                               sha256: Self.hex(hasher.finalize()))
        let result = Darwin.close(descriptor)
        descriptor = -1
        var url = directory.appendingPathComponent(name)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        if frames > 0 { segments.append(info) }
        frames = 0
        if result != 0 { throw Self.error(errno) }
    }

    private static func error(_ code: Int32) -> CaptureError {
        code == ENOSPC || code == EDQUOT
            ? .insufficientStorage
            : .writeFailed(String(cString: strerror(code)))
    }
}
