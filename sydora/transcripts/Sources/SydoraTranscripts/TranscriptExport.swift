import Foundation

public enum ExportFormat: Sendable {
    /// Text only, one block per transcript.
    case plainText
    /// Everything stored, timing included, without the profile name.
    case json
}

/// Exported records leave the protection of the library: the caller writes
/// them only where the user chose (a save panel), never to a default place.
enum TranscriptExport {
    struct Exported: Codable {
        let id: UUID
        let createdAt: Date
        let language: String?
        let state: TranscriptState
        let text: String
        let segments: [Segment]
    }

    static func render(_ transcripts: [Transcript], as format: ExportFormat) throws -> Data {
        switch format {
        case .plainText:
            let blocks = transcripts.map { t in
                let date = ISO8601DateFormatter().string(from: t.createdAt)
                let header = [date, t.language, t.state == .partial ? "partial" : nil].compactMap { $0 }.joined(separator: " · ")
                return header + "\n\n" + t.text
            }
            return Data((blocks.joined(separator: "\n\n---\n\n") + "\n").utf8)
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let rows = transcripts.map {
                Exported(id: $0.id, createdAt: $0.createdAt, language: $0.language, state: $0.state,
                         text: $0.text, segments: $0.segments)
            }
            return try encoder.encode(rows)
        }
    }
}
