import Foundation

/// The profile a transcript belongs to: a Chromium profile directory name
/// (`Default`, `Profile 2`, …). It is the isolation boundary, as for the
/// command bar's history (sydora/docs/IDENTITY-ISOLATION.md).
public struct ProfileScope: Sendable, Hashable {
    public let profile: String
    /// A private window's scope: by default nothing of it is stored.
    public let isPrivate: Bool

    public init(profile: String, isPrivate: Bool = false) throws {
        guard ProfileScope.isValidName(profile) else { throw LibraryError.invalidProfile }
        self.profile = profile
        self.isPrivate = isPrivate
    }

    /// Chromium profile folder names: letters, digits, space, `_` and `-`.
    /// Anything else (a path separator, `..`) is refused, never cleaned.
    static func isValidName(_ name: String) -> Bool {
        guard (1...64).contains(name.count), name != ".", name != ".." else { return false }
        return name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "_" || $0 == "-"
        }
    }
}

public enum TranscriptState: String, Codable, Sendable {
    case complete
    /// Recognition stopped before the end (cancelled, cut off): kept and labelled.
    case partial
}

/// A timed span of the transcript (seconds from the start of the audio).
public struct TimedText: Codable, Sendable, Equatable {
    public let start: Double
    public let end: Double
    public let text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct Segment: Codable, Sendable, Equatable {
    public let span: TimedText
    public let words: [TimedText]

    public init(span: TimedText, words: [TimedText] = []) {
        self.span = span
        self.words = words
    }
}

/// What recognition hands over to be kept. By construction it has no field
/// for audio, page addresses or credentials: the contract stores only text,
/// timing, language, state and the session it came from.
public struct TranscriptDraft: Sendable, Equatable {
    public let session: String
    public let text: String
    public let language: String?
    public let segments: [Segment]
    public let state: TranscriptState

    public init(session: String, text: String, language: String? = nil,
                segments: [Segment] = [], state: TranscriptState = .complete) {
        self.session = session
        self.text = text
        self.language = language
        self.segments = segments
        self.state = state
    }
}

/// A stored transcript, as read back for its own profile.
public struct Transcript: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let profile: String
    public let session: String
    public let createdAt: Date
    public let text: String
    public let language: String?
    public let segments: [Segment]
    public let state: TranscriptState

    init(id: UUID, profile: String, createdAt: Date, draft: TranscriptDraft) {
        self.id = id
        self.profile = profile
        self.session = draft.session
        self.createdAt = createdAt
        self.text = draft.text
        self.language = draft.language
        self.segments = draft.segments
        self.state = draft.state
    }
}

enum DraftValidation {
    static let maxSessionLength = 128
    static let maxLanguageLength = 35 // BCP 47 tags fit.

    /// Refuses what the contract does not allow instead of storing it.
    static func check(_ draft: TranscriptDraft) throws {
        guard !draft.text.isEmpty else { throw LibraryError.invalidTranscript("empty text") }
        guard (1...maxSessionLength).contains(draft.session.count) else {
            throw LibraryError.invalidTranscript("session identifier length")
        }
        if let language = draft.language {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
            guard (1...maxLanguageLength).contains(language.count),
                  language.unicodeScalars.allSatisfy(allowed.contains) else {
                throw LibraryError.invalidTranscript("language tag")
            }
        }
        guard isOpaqueIdentifier(draft.session) else {
            throw LibraryError.invalidTranscript("session identifier must be opaque")
        }
        for segment in draft.segments {
            try checkSpan(segment.span)
            for word in segment.words {
                try checkSpan(word)
                guard word.start >= segment.span.start, word.end <= segment.span.end else {
                    throw LibraryError.invalidTranscript("word outside its segment")
                }
            }
        }
    }

    private static func checkSpan(_ span: TimedText) throws {
        guard span.start.isFinite, span.end.isFinite, span.start >= 0, span.end >= span.start else {
            throw LibraryError.invalidTranscript("timing")
        }
    }

    /// A session identifier is an opaque id (letters, digits, `_`, `-`), so
    /// it can never carry the page it ran on, a host or a token.
    private static func isOpaqueIdentifier(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "_" || $0 == "-"
        }
    }
}
