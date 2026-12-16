import CryptoKit
import Foundation

public enum CaptureError: Error, Equatable, Sendable {
    case permissionDenied
    case sourceUnavailable
    case sourceLost
    case insufficientStorage
    case writeFailed(String)
    case invalidProfile
    case invalidTransition
}

public enum CaptureEndReason: String, Codable, Equatable, Sendable {
    case stopped
    case limitReached = "limit_reached"
    case failed
}

public enum CaptureState: Equatable, Sendable {
    case ready
    case capturing
    case paused
    case finishing
    case failed(CaptureError)

    /// True while a source or a file may be held.
    public var isActive: Bool {
        switch self {
        case .capturing, .paused, .finishing: true
        case .ready, .failed: false
        }
    }

    public enum Action: Sendable { case start, pause, resume, stop }

    public func allows(_ action: Action) -> Bool {
        switch (self, action) {
        case (.ready, .start), (.failed, .start): true
        case (.capturing, .pause), (.paused, .resume): true
        case (.capturing, .stop), (.paused, .stop): true
        default: false
        }
    }
}

/// Identity of the profile a capture belongs to; becomes a directory name,
/// so it is restricted to a safe alphabet (no traversal, no separators).
public struct CaptureProfile: Equatable, Sendable {
    public let id: String

    public init(id: String) throws {
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard (1...64).contains(id.count),
              id.unicodeScalars.allSatisfy({ allowed.contains($0) })
        else { throw CaptureError.invalidProfile }
        self.id = id
    }

    /// A browser profile directory ("Default", "Profile 1", …) as a capture
    /// identity: its SHA-256, so any name maps to the safe alphabet, stays
    /// stable across launches and never collides with another profile.
    public init(browserProfile name: String) throws {
        guard !name.isEmpty else { throw CaptureError.invalidProfile }
        let digest = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        try self.init(id: "p-" + digest.prefix(32))
    }
}

public struct CaptureConfiguration: Equatable, Sendable {
    public var secondsPerSegment: Int
    public var maxSegments: Int
    public var minimumFreeBytes: Int64

    public init(secondsPerSegment: Int = 60, maxSegments: Int = 60,
                minimumFreeBytes: Int64 = 50_000_000) {
        self.secondsPerSegment = max(1, secondsPerSegment)
        self.maxSegments = max(1, maxSegments)
        self.minimumFreeBytes = max(0, minimumFreeBytes)
    }
}
