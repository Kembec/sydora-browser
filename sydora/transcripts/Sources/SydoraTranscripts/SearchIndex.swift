import Foundation

/// The search index lives only in memory and is rebuilt from the sealed
/// records when the library opens: no plaintext index, cache or journal on
/// disk, so deleting a record leaves nothing of it behind.
struct SearchIndex: Sendable {
    private var tokens: [UUID: Set<String>] = [:]

    mutating func insert(_ transcript: Transcript) {
        tokens[transcript.id] = SearchIndex.tokenize(transcript.text)
    }

    mutating func remove(_ id: UUID) {
        tokens[id] = nil
    }

    mutating func removeAll() {
        tokens.removeAll()
    }

    /// Ids whose text has, for every word of the query, a word starting
    /// with it (case and accent insensitive).
    func matches(_ query: String) -> Set<UUID> {
        let wanted = SearchIndex.tokenize(query)
        guard !wanted.isEmpty else { return [] }
        var found: Set<UUID> = []
        for (id, words) in tokens where wanted.allSatisfy({ w in words.contains { $0.hasPrefix(w) } }) {
            found.insert(id)
        }
        return found
    }

    static func tokenize(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let parts = folded.components(separatedBy: CharacterSet.alphanumerics.inverted)
        return Set(parts.filter { !$0.isEmpty })
    }
}
