import OpenArchLocalization
import SwiftUI

/// Over a space's name: the profile it uses (local name and color) and, if
/// the user checks, the Google accounts signed in to that profile.
struct ProfileCard: View {
    let browser: BrowserWindowController
    let space: Space

    var body: some View {
        let library = browser.library
        let profile = library.profile(id: space.profileID)
        let others = library.spaces.filter { $0 !== space && $0.profileID == profile.id }.map(\.name)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(Color(nsColor: library.color(for: profile))).frame(width: 10, height: 10)
                Text(L("Profil: %@", profile.name)).font(.system(size: 13, weight: .semibold))
            }
            account(GoogleAccounts.shared.state(for: profile.id), profileID: profile.id)
            if !others.isEmpty {
                Text(L("Auch in: %@", others.joined(separator: ", ")))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 260, alignment: .leading)
    }

    /// Nothing about Google until the user asks: then one check with this
    /// profile's own cookies, kept in memory, forgotten on request.
    @ViewBuilder
    private func account(_ state: GoogleAccounts.State?, profileID: String) -> some View {
        switch state {
        case .accounts(let accounts) where !accounts.isEmpty:
            ForEach(accounts.prefix(3), id: \.email) { account in
                HStack(spacing: 9) {
                    initials(account)
                    VStack(alignment: .leading, spacing: 1) {
                        if let name = account.name {
                            Text(name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        }
                        Text(account.email).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            forgetButton(profileID)
        case .accounts:
            Text("Nicht bei Google angemeldet").font(.system(size: 12)).foregroundStyle(.secondary)
            forgetButton(profileID)
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Google-Konto wird geprüft …").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        case .unknown:
            Text("Google-Konto unbekannt (offline?)").font(.system(size: 12)).foregroundStyle(.secondary)
            checkButton(profileID)
        case nil:
            Text("Sydora fragt Google nicht, welches Konto hier angemeldet ist.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            checkButton(profileID)
        }
    }

    private func checkButton(_ profileID: String) -> some View {
        Button("Google-Konto prüfen") { GoogleAccounts.shared.check(profileID) }
            .controlSize(.small)
            .help(L("Fragt Google einmal mit den Cookies dieses Profils. Die Antwort bleibt nur bis zum Beenden auf diesem Mac."))
    }

    private func forgetButton(_ profileID: String) -> some View {
        Button("Vergessen") { GoogleAccounts.shared.forget(profileID) }
            .controlSize(.small).buttonStyle(.link)
    }

    private func initials(_ account: GoogleAccounts.Account) -> some View {
        Circle().fill(Color.accentColor.opacity(0.8))
            .overlay(Text(String((account.name ?? account.email).prefix(1)).uppercased())
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white))
            .frame(width: 28, height: 28)
    }
}
