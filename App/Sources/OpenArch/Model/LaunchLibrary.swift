import Foundation

// Sydora: Library.json is read and decoded once per launch.
//
// Before Chromium starts, main.swift needs two settings (Widevine and
// FairPlay in Chromium); OpenArch parsed the whole file with
// JSONSerialization for each of them, and Library.load() then read and
// decoded it a third time. Now the first use decodes it, the launch-time
// readers take their settings from that, and Library.load() takes the
// decoded library itself. The copy is used only while the file on disk is
// unchanged (size and modification date), and it is dropped once the
// library has it. Measured in sydora/docs/PERFORMANCE.md.
//
// Launch code runs on the main thread only, as AppPaths.isSelfTest does.
enum LaunchLibrary {
    private struct Stamp: Equatable {
        let size: Int
        let modified: Date
    }

    private struct Snapshot {
        let data: LibraryData?
        let stamp: Stamp?
    }

    nonisolated(unsafe) private static var snapshot: Snapshot?

    static var url: URL { AppPaths.support.appendingPathComponent("Library.json") }

    static func decode(_ raw: Data) -> LibraryData? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(LibraryData.self, from: raw)
    }

    private static func stamp() -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return Stamp(size: size, modified: modified)
    }

    /// The saved library, decoded on first use; nil when there is no file or
    /// it does not decode.
    static var data: LibraryData? {
        let current = stamp()
        if let snapshot, snapshot.stamp == current { return snapshot.data }
        let decoded = (try? Data(contentsOf: url)).flatMap(decode)
        snapshot = Snapshot(data: decoded, stamp: current)
        return decoded
    }

    /// The settings the library starts with: the saved ones, or the defaults
    /// when Library.load() starts a new library (no file, a file that does
    /// not decode, or no spaces).
    static var settings: Settings {
        guard let data, !data.spaces.isEmpty else { return Settings() }
        return data.settings ?? Settings()
    }

    /// Hands the decoded library to Library.load() and forgets it, so its
    /// memory is not kept for the whole session.
    static func take() -> LibraryData? {
        defer { snapshot = nil }
        return data
    }
}
