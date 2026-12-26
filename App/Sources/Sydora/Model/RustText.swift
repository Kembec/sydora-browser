import Foundation
import SydoraRustCore

/// Sydora: text to and from the Rust core (sydora/core).
extension SydoraText {
    var string: String {
        String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
    }
}

extension String {
    /// The text as the core reads it, valid during |body| only.
    func withCore<Result>(_ body: (SydoraText) -> Result) -> Result {
        var text = self
        return text.withUTF8 { body(SydoraText(bytes: $0.baseAddress, length: $0.count)) }
    }

    /// Letters with accents in one piece, as they are typed: the core
    /// compares bytes. Free for the plain text most addresses are.
    fileprivate var composed: String {
        utf8.allSatisfy { $0 < 0x80 } ? self : precomposedStringWithCanonicalMapping
    }
}

/// What was typed, compared with many texts (sydora/core/src/filter.rs):
/// a text matches when every word is in it, whatever the case.
final class TextFilter {
    private let handle: OpaquePointer?

    init(_ typed: String) {
        handle = typed.composed.withCore { sydora_filter_new($0) }
    }

    deinit {
        sydora_filter_free(handle)
    }

    func matches(_ fields: String...) -> Bool {
        fields.joined(separator: " ").composed.withCore { sydora_filter_matches(handle, $0) }
    }
}
