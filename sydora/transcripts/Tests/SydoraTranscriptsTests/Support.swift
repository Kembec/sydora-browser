import Darwin
import Foundation
@testable import SydoraTranscripts

/// A throwaway library folder; never the everyday data folder.
final class TempRoot {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sydora-transcripts-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// Every byte of every file under the root.
    func allFiles() -> [(URL, Data)] {
        let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey])
        var out: [(URL, Data)] = []
        while let file = walker?.nextObject() as? URL {
            if let data = try? Data(contentsOf: file), (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                out.append((file, data))
            }
        }
        return out
    }
}

/// Writes part of the file, then fails as a full disk would.
struct FullDiskWriter: StagingWriter {
    func write(_ data: Data, to url: URL) throws {
        try data.prefix(data.count / 2).write(to: url)
        throw RecordFiles.error(ENOSPC)
    }
}

/// Simulates a process killed mid-write: half a file left in staging, no rename.
struct KilledWriter: StagingWriter {
    struct Killed: Error {}
    func write(_ data: Data, to url: URL) throws {
        try data.prefix(data.count / 3).write(to: url)
        throw Killed()
    }
}

func scope(_ name: String, isPrivate: Bool = false) -> ProfileScope {
    try! ProfileScope(profile: name, isPrivate: isPrivate)
}

/// A synthetic recognition result: no motor needed.
func syntheticDraft(_ text: String = "Reunión de diseño: revisar el índice de búsqueda local",
                    state: TranscriptState = .complete) -> TranscriptDraft {
    let words = text.split(separator: " ").enumerated().map { i, w in
        TimedText(start: Double(i) * 0.5, end: Double(i) * 0.5 + 0.4, text: String(w))
    }
    let end = (words.last?.end ?? 0) + 0.1
    return TranscriptDraft(session: "session-\(UUID().uuidString.prefix(8))", text: text, language: "es-PE",
                           segments: [Segment(span: TimedText(start: 0, end: end, text: text), words: words)],
                           state: state)
}

func contains(_ haystack: Data, _ needle: String) -> Bool {
    haystack.range(of: Data(needle.utf8)) != nil
}
