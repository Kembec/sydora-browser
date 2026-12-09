import AppKit
import Observation
import OpenArchCore

/// Which Google accounts a profile's web pages are signed in to, ONLY when
/// the user asks (a "Prüfen" button on the profile card or in the
/// onboarding). Sydora's identity is local: profiles have local names,
/// colors and initials; it never asks Google on its own, on start, on a
/// space switch or on hover, and never downloads account pictures
/// (sydora/docs/PRIVACY-CONSTITUTION.md, PRIV-ID-1).
///
/// The check is one request to Google's account list (ListAccounts, the
/// list Chromium itself keeps per profile) with that profile's own cookies,
/// so it reveals nothing Google does not already see from that profile's
/// pages. The answer stays in memory, per profile, until the user forgets
/// it, the profile goes away or Sydora quits. If ListAccounts changes or
/// fails, the check says "unknown": nothing else depends on it.
@MainActor @Observable
final class GoogleAccounts {
    static let shared = GoogleAccounts()

    struct Account: Equatable {
        var name: String?
        var email: String
    }

    enum State: Equatable {
        case checking
        /// [] when nobody is signed in.
        case accounts([Account])
        /// No answer (offline, or Google answered with something else).
        case unknown
    }

    static let listAccountsURL = URL(string: "https://accounts.google.com/ListAccounts?gpsia=1&source=ChromiumBrowser&json=standard")!
    /// More would not fit the card; nothing beyond this is kept.
    static let maxAccounts = 5

    /// By profile directory. Bounded by the number of profiles.
    private(set) var states: [String: State] = [:]

    /// The self-test's answer by profile directory; the self-test never asks
    /// Google.
    @ObservationIgnored var testAnswer: ((String) -> [Account]?)?
    /// How many checks reached the network (the self-test proves hovers and
    /// space switches add none).
    @ObservationIgnored private(set) var requests = 0

    func state(for profileID: String) -> State? {
        states[profileID]
    }

    /// The user pressed "Prüfen" for this profile.
    func check(_ profileID: String) {
        guard states[profileID] != .checking else { return }
        states[profileID] = .checking
        if AppPaths.isSelfTest {
            let answer = testAnswer?(profileID)
            after(0.2) {
                guard self.states[profileID] == .checking else { return }   // forgotten meanwhile
                self.states[profileID] = answer.map { .accounts(Array($0.prefix(Self.maxAccounts))) } ?? .unknown
            }
            return
        }
        requests += 1
        Task {
            let profile = OACProfile(directoryName: profileID)
            let (data, status) = await ChromiumFetch.authenticated(Self.listAccountsURL, as: profile)
            // Forgotten while the answer was on its way: keep forgetting.
            guard states[profileID] == .checking else { return }
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if status == 200, let accounts = Self.accounts(fromListAccounts: text) {
                states[profileID] = .accounts(Array(accounts.prefix(Self.maxAccounts)))
            } else {
                states[profileID] = .unknown
            }
        }
    }

    /// Drops what a check learned about a profile (the user's "Vergessen",
    /// or the profile was removed).
    func forget(_ profileID: String) {
        states[profileID] = nil
    }

    /// Keeps answers only for profiles that still exist.
    func keepOnly(_ profileIDs: Set<String>) {
        for id in states.keys where !profileIDs.contains(id) { states[id] = nil }
    }

    /// The signed-in accounts from Google's ListAccounts answer, first the
    /// primary one; [] when nobody is signed in, nil when |text| is not that
    /// answer (an error or sign-in page). Field 3 of an entry is its email,
    /// 2 the name; field 9 is 0 for an account signed out. Nothing else
    /// (pictures, ids) is read.
    nonisolated static func accounts(fromListAccounts text: String) -> [Account]? {
        guard let start = text.range(of: "[\"gaia.l.a.r\"")?.lowerBound,
              let end = text.range(of: "]", options: .backwards)?.upperBound, start < end,
              let data = String(text[start..<end]).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [Any], root.count >= 2,
              let list = root[1] as? [Any] else { return nil }
        var accounts: [Account] = []
        for case let entry as [Any] in list {
            guard entry.count > 3, let email = entry[3] as? String, email.contains("@") else { continue }
            if entry.count > 9, let valid = entry[9] as? Int, valid == 0 { continue }
            let name = (entry[2] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            accounts.append(Account(name: name, email: email))
        }
        return accounts
    }
}

/// Colors that tell profiles apart: the ring around a space's icon.
let profileColorPresets = ["#3B82F6", "#F59E0B", "#10B981", "#EF4444", "#8B5CF6", "#EC4899", "#14B8A6", "#F97316"]

extension Library {
    /// A profile's color, by its place in the list of profiles.
    func color(for profile: Profile) -> NSColor {
        let index = profiles.firstIndex { $0 === profile } ?? 0
        return NSColor(hex: profileColorPresets[index % profileColorPresets.count]) ?? .systemBlue
    }
}
