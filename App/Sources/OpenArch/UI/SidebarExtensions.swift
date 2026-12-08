import AppKit
import OpenArchCore
import SwiftUI

/// Counts the changes to the extensions' actions (installed, removed,
/// pinned, a badge or icon), so views that show them read them again.
/// Chrome reports each change once per page that lists extensions, often
/// several in a row: they count as one.
@MainActor @Observable
final class ExtensionChanges {
    static let shared = ExtensionChanges()

    private(set) var revision = 0
    @ObservationIgnored private var pending = false

    func start() {
        OACPane.extensionsChangedHandler = {
            MainActor.assumeIsolated { ExtensionChanges.shared.changed() }
        }
    }

    private func changed() {
        guard !pending else { return }
        pending = true
        after(0.05) { [self] in
            pending = false
            revision += 1
        }
    }
}

/// The pinned extensions in the sidebar, below the address (as Arc has
/// them), while the toolbar above the page, which has them too, is hidden.
/// A click runs the extension on the page in front; its popup opens at the
/// pointer.
struct SidebarExtensions: View {
    let browser: BrowserWindowController
    let theme: SpaceTheme

    var body: some View {
        let pane = browser.state.activeItem?.kind == .tab ? browser.state.activeItem?.pane as? OACPane : nil
        // Read again on every change, and for each page (badges and whether
        // an action is on are per page).
        let _ = ExtensionChanges.shared.revision
        let _ = browser.state.activeItem?.currentURL
        let pinned = OACPane.panesHaveWindows ? [] : (pane?.extensions ?? []).filter(\.pinned)
        // Sydora: in the space's title row, not a row of their own.
        if let pane, !pinned.isEmpty {
            HStack(spacing: 0) {
                ForEach(pinned, id: \.identifier) { info in
                    SidebarExtensionButton(info: info, theme: theme) {
                        pane.runExtension(info.identifier, from: NSRect(origin: NSEvent.mouseLocation, size: .zero))
                    } unpin: {
                        pane.setExtension(info.identifier, pinned: false)
                    }
                }
            }
        }
    }
}

private struct SidebarExtensionButton: View {
    let info: OACExtensionInfo
    let theme: SpaceTheme
    let run: () -> Void
    let unpin: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: run) {
            Image(nsImage: info.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 15, height: 15)
                .opacity(info.activeOnPage ? 1 : 0.45)
                .overlay(alignment: .topTrailing) {
                    // Sydora: a small badge on the icon's corner, not over it.
                    if !info.badge.isEmpty {
                        Text(info.badge)
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 2)
                            .frame(minWidth: 10, minHeight: 9)
                            .background(Capsule().fill(Color.red))
                            .offset(x: 5, y: -4)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.foreground.opacity(hovering ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(info.name)
        .contextMenu {
            Button("Von der Leiste lösen", action: unpin)
        }
    }
}
