import AppKit

/// Dragging the sidebar's inner edge.
///
/// Sydora: every window shows the same width (Settings.sidebarWidth). While
/// the drag lasts only the window under the pointer follows it, from
/// `BrowserState.sidebarDragWidth`: writing the setting on every frame made
/// each window's whole sidebar and page lay out again, on every display.
/// The other windows take the width when the button is let go.
extension BrowserWindowController {
    func beginSidebarResize() {
        state.isResizingSidebar = true
    }

    func endSidebarResize() {
        state.isResizingSidebar = false
        guard let width = state.sidebarDragWidth else { return }
        setSidebarWidth(width)
        state.sidebarDragWidth = nil
    }

    /// Makes it |x| wide. Narrow enough (far to the left, or to the right
    /// with the sidebar there), it collapses like Arc's; dragging back out
    /// (still holding) opens it again. A drag that collapses the sidebar
    /// leaves the width as it was before the drag.
    func resizeSidebar(to x: CGFloat) {
        if x < 150 {
            guard state.sidebarVisible else { return }
            state.sidebarVisible = false
            state.sidebarDragWidth = nil
            layoutContent()
            return
        }
        if !state.sidebarVisible {
            guard x > 200 else { return }
            state.sidebarVisible = true
        }
        let width = Double(max(200, min(440, (x + 4).rounded())))
        if state.isResizingSidebar {
            if state.sidebarDragWidth != width { state.sidebarDragWidth = width }
            layoutContent()
        } else {
            setSidebarWidth(width)
        }
    }

    /// Every window shows the shared width, so every window lays out again.
    private func setSidebarWidth(_ width: Double) {
        defer { layoutContent() }
        guard library.settings.sidebarWidth != width else { return }
        library.settings.sidebarWidth = width
        let others = (NSApp.delegate as? AppDelegate)?.browsers.filter { $0 !== self } ?? []
        others.forEach { $0.layoutContent() }
        library.setNeedsSave()
    }
}
