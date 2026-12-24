import SwiftUI
import SydoraCore
import SydoraLocalization

/// The content blocker in the Site Control Center: whether it works on this
/// site, how many requests it stopped here, and the switch that leaves the
/// site alone (for a page that breaks without its ads).
struct ContentBlockerRow: View {
    let browser: BrowserWindowController
    let item: Item
    /// Read when the panel opens and after a change: no timer keeps it live.
    @State private var blocked = 0

    private var availability: SiteBlocking.Availability {
        SiteBlocking.availability(state: PrivacyShield.state, isWebKit: item.pane?.engine == .webKit)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
                Text("Werbung blockieren").font(.system(size: 13))
                Spacer()
                Toggle("Werbung blockieren", isOn: Binding(get: { isOn }, set: { change(to: $0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(availability != .available)
            }
            .frame(height: 26)
            Text(explanation)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear(perform: refresh)
    }

    private var isOn: Bool {
        availability == .available
            && !PrivacyShield.isExcepted(item.currentURL, saved: browser.library.settings.contentBlockerExceptions)
    }

    private var symbol: String { isOn ? "shield.lefthalf.filled" : "shield.slash" }

    private var explanation: String {
        switch availability {
        case .webKitPage: return L("Diese Seite läuft mit Safaris Engine, dort blockiert Sydora nichts.")
        case .unsupportedEngine: return L("Diese Chromium-Version kann noch nicht blockieren.")
        case .noLists: return L("Diesem Build fehlen die Filterlisten, es wird nichts blockiert.")
        case .turnedOff: return L("In den Einstellungen ausgeschaltet.")
        case .available: break
        }
        if !isOn { return L("Auf dieser Website lädt alles, auch Werbung und Tracker.") }
        switch blocked {
        case 0: return L("Seit dem Start von Sydora nichts blockiert.")
        case 1: return L("Seit dem Start von Sydora 1 Anfrage blockiert.")
        default: return L("Seit dem Start von Sydora %@ Anfragen blockiert.", blocked.formatted())
        }
    }

    private func refresh() {
        blocked = PrivacyShield.blockedCount(on: item.currentURL, isPrivate: browser.isPrivate)
    }

    private func change(to on: Bool) {
        let library = browser.library
        let saved = library.settings.contentBlockerExceptions
        let next = PrivacyShield.setBlocking(on, on: item.currentURL, saved: saved, isPrivate: browser.isPrivate)
        if next != saved {
            library.settings.contentBlockerExceptions = next
            library.setNeedsSave()
        }
        library.settings.applyToChromium()
        refresh()
        item.pane?.reload()
    }
}

/// Settings › Allgemein › Werbung und Tracker: what the section says about
/// the blocker's state.
enum ContentBlockerText {
    static func detail(_ state: PrivacyShield.State) -> String {
        switch state {
        case .unsupportedEngine: "Diese Chromium-Version kann noch nicht blockieren."
        case .noLists: "Diesem Build fehlen die Filterlisten, es wird nichts blockiert."
        case .protected, .off:
            "Anfragen an bekannte Werbe- und Tracking-Server werden gestoppt und leere Werbeflächen ausgeblendet, auch in privaten Fenstern. Gilt für Seiten, die du ab jetzt lädst."
        }
    }
}
