import CryptoKit
import Foundation

public struct SegmentInfo: Codable, Equatable, Sendable {
    public var name: String
    public var frames: Int
    public var bytes: Int
    public var sha256: String
}

/// `capture.json`: what makes the end of a capture verifiable.
public struct CaptureManifest: Codable, Equatable, Sendable {
    public static let fileName = "capture.json"

    public var profile: String
    public var session: String
    public var source: String
    public var sampleRate: Int
    public var totalFrames: Int
    public var segments: [SegmentInfo]
    public var completed: Bool
    public var endReason: CaptureEndReason

    public var durationSeconds: Double { Double(totalFrames) / Double(sampleRate) }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    public static func load(directory: URL) throws -> CaptureManifest {
        let data = try Data(contentsOf: directory.appendingPathComponent(fileName))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(CaptureManifest.self, from: data)
    }

    /// Re-reads every segment and recomputes its size and SHA-256.
    public static func verify(directory: URL) -> Bool {
        guard let manifest = try? load(directory: directory),
              manifest.totalFrames == manifest.segments.reduce(0, { $0 + $1.frames })
        else { return false }
        for segment in manifest.segments {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(segment.name)),
                  data.count == segment.bytes, data.count == segment.frames * 2,
                  SegmentWriter.hex(SHA256.hash(data: data)) == segment.sha256
            else { return false }
        }
        return true
    }

    func write(to directory: URL) throws {
        let url = directory.appendingPathComponent(Self.fileName)
        try Self.encoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
