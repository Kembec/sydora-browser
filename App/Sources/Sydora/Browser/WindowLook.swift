import AppKit

/// Everything a window's look is made of (BrowserWindowController.applyTheme).
/// Two that are equal are drawn the same, so the second is not drawn.
@MainActor
struct WindowLook: @MainActor Equatable {
    let theme: SpaceTheme
    let active: Bool
    let glassTint: Double?
    let colorHex: String
    /// The colors are drawn for the window's size.
    let size: CGSize
    let reducesTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    /// Agent chats are light or dark like the app, not like the space.
    let appearance = NSApp.effectiveAppearance.name
}
