import Foundation

/// Errors never carry transcript text, the profile name or a path: they
/// can reach a log or a crash report.
public enum LibraryError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidProfile
    /// A private window's transcripts are not stored (the default).
    case privateScopeNotStored
    case invalidTranscript(String)
    case notFound
    /// The record exists but does not open with this profile's key.
    case unreadable
    case recordTooLarge(limit: Int)
    case libraryFull(limit: Int)
    case diskFull
    case emptySelection
    case keyUnavailable
    case io(Int32)

    public var description: String {
        switch self {
        case .invalidProfile: "invalid profile name"
        case .privateScopeNotStored: "private windows do not store transcripts"
        case .invalidTranscript(let why): "transcript refused: \(why)"
        case .notFound: "transcript not found"
        case .unreadable: "transcript cannot be opened"
        case .recordTooLarge(let limit): "transcript larger than \(limit) bytes"
        case .libraryFull(let limit): "library limit reached (\(limit))"
        case .diskFull: "not enough disk space"
        case .emptySelection: "nothing selected to export"
        case .keyUnavailable: "library key unavailable"
        case .io(let code): "file error \(code)"
        }
    }
}
