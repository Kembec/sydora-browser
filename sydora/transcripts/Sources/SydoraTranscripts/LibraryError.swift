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
    /// The library was erased; open a new one.
    case libraryClosed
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
        case .libraryClosed: "library erased"
        case .io(let code): "file error \(code)"
        }
    }
}

extension LibraryError {
    /// Any error from the file system as a `LibraryError` without its path
    /// (a Cocoa error's description names the file, and the path names the
    /// macOS user).
    static func scrubbed(_ error: Error) -> LibraryError {
        if let error = error as? LibraryError { return error }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return RecordFiles.error(Int32(ns.code)) }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return RecordFiles.error(Int32(underlying.code))
        }
        return .io(-1)
    }

    /// Runs `body`, letting only path-free errors out.
    static func scrubbing<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw scrubbed(error)
        }
    }
}
