import Foundation
import SydoraLocalization

/// Sydora: manual protection of a tab (RF-003). Sydora frees memory by
/// closing pages nobody looks at (sleepInactiveTabs, and the resource
/// governor where it runs); it protects what it can see — sound, calls,
/// pages that would ask before leaving, unsaved fields. Some work it
/// cannot see: a remote terminal, an upload, a long AI generation, a
/// sign-in flow in progress. For those the user keeps the tab awake
/// (command bar: "Tab wach halten"); keepsAwake honours it, so every path
/// that puts tabs to sleep does.
///
/// Bounded: at most `limit` tabs at once, so the protection cannot turn
/// into "everything stays loaded"; nothing is kept awake by domain, and
/// the protection ends with the session (it is not saved).
extension BrowserWindowController {
    static let keepAwakeLimit = 12

    func toggleKeepAwake(_ tab: Item) {
        if tab.keptAwakeByUser {
            tab.keptAwakeByUser = false
            showToast(L("Der Tab darf wieder schlafen"), symbol: "moon.zzz")
            return
        }
        let kept = library.allContainers.flatMap(\.allTabs).filter(\.keptAwakeByUser).count
        guard kept < Self.keepAwakeLimit else {
            // Guide, don't fail: say what to do.
            showToast(L("Schon %d Tabs werden wach gehalten. Gib zuerst einen frei (Befehlsleiste: „Tab darf wieder schlafen“).",
                        Self.keepAwakeLimit), symbol: "exclamationmark.triangle.fill", closable: true)
            return
        }
        tab.keptAwakeByUser = true
        showToast(L("Der Tab bleibt wach, bis du ihn freigibst oder die App beendest"), symbol: "bolt.shield")
    }
}
