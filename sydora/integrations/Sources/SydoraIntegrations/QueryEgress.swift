import Foundation

/// Whether text the user is still typing may leave the Mac, for features
/// that send unconfirmed input to a remote service (today: opt-in search
/// suggestions). sydora/docs/PRIVACY-CONSTITUTION.md, PRIV-SEARCH-2.
///
/// The feature must already be switched on by the user; this decides, per
/// keystroke, what never goes even then: addresses and paths, commands,
/// e-mail addresses and user@host targets, phone and card numbers, things
/// that look like secrets, and names Sydora knows as the user's own
/// (spaces, folders, agent chats). When in doubt, the text stays local.
public enum QueryEgress {
    public enum Verdict: Equatable, Sendable {
        case allowed
        case withheld(Reason)
    }

    public enum Reason: String, Equatable, Sendable {
        case length, path, command, email, number, secret, localName
    }

    /// Prefixes of credentials that are common enough to recognise.
    static let secretPrefixes = ["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-", "sk_live_",
                                 "rk_live_", "xoxb-", "xoxp-", "xoxa-", "akia", "asia", "aiza", "ya29.", "eyj",
                                 "-----begin", "npm_", "pypi-", "hf_", "shpat_"]

    public static func verdict(for raw: String, localNames: [String] = []) -> Verdict {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...100).contains(text.count) else { return .withheld(.length) }
        let lower = text.lowercased()
        if text.contains("/") || text.contains("\\") || text.hasPrefix("~") || text.hasPrefix(".") {
            return .withheld(.path)
        }
        if let first = text.first, ">!$#:@`".contains(first) { return .withheld(.command) }
        if ["|", "&&", ";", "`", "$(", "--"].contains(where: text.contains) { return .withheld(.command) }
        if isEmail(lower) { return .withheld(.email) }
        if digitRun(text) >= 7 { return .withheld(.number) }
        let words = lower.split(whereSeparator: \.isWhitespace)
        if words.contains(where: { word in secretPrefixes.contains { word.hasPrefix($0) } && word.count >= 12 }) {
            return .withheld(.secret)
        }
        if words.contains(where: looksRandom) { return .withheld(.secret) }
        let names = localNames.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 3 }
        if names.contains(where: { $0 == lower || ($0.hasPrefix(lower) && lower.count >= 3) || lower.hasPrefix($0) }) {
            return .withheld(.localName)
        }
        return .allowed
    }

    public static func mayLeave(_ text: String, localNames: [String] = []) -> Bool {
        verdict(for: text, localNames: localNames) == .allowed
    }

    static func isEmail(_ text: String) -> Bool {
        text.split(whereSeparator: \.isWhitespace).contains { word in
            let parts = word.split(separator: "@", omittingEmptySubsequences: false)
            // user@host.example, and user@host without a dot (an ssh target).
            return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
        }
    }

    /// The longest run of digits, ignoring the separators of phone and card
    /// numbers (space, -, ., (, ), +): 7 or more is a number to keep local.
    static func digitRun(_ text: String) -> Int {
        var longest = 0, current = 0
        for character in text {
            if character.isNumber {
                current += 1
                longest = max(longest, current)
            } else if !" -.()+".contains(character) {
                current = 0
            }
        }
        return longest
    }

    /// A long word mixing letters and digits (a token, a hash, a key).
    static func looksRandom(_ word: Substring) -> Bool {
        guard word.count >= 20 else { return false }
        let letters = word.filter(\.isLetter).count
        let digits = word.filter(\.isNumber).count
        return letters > 0 && digits >= 3
    }
}
