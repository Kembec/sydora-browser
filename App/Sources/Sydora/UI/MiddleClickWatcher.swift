import AppKit
import SwiftUI

/// What a sidebar row does with a click of the middle button (the wheel).
/// SwiftUI has no gesture for that button, so a row watches the app's events
/// while the pointer is over it.
///
/// The watch is app-wide, and a row does not always hear the pointer leave
/// (a menu, a scroll or a window change in between), so it takes only a
/// click that lands on the row itself: a middle click anywhere else, such as
/// on a link in a page to open it in a new tab, goes on untouched.
@MainActor
final class MiddleClickWatcher {
    /// A view the size of the row, in the row's window.
    weak var anchor: NSView?
    var action: () -> Void = {}
    private var monitor: Any?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) { [weak self] event in
            guard event.buttonNumber == 2 else { return event }
            let window = event.window
            let location = event.locationInWindow
            let taken = MainActor.assumeIsolated { () -> Bool in
                guard let self, Self.lands(in: window, at: location, on: self.anchor) else { return false }
                self.action()
                return true
            }
            return taken ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Whether a click in |window| at |location| (window coordinates) lands
    /// on |anchor|.
    static func lands(in window: NSWindow?, at location: NSPoint, on anchor: NSView?) -> Bool {
        guard let anchor, let window, anchor.window === window, !anchor.isHiddenOrHasHiddenAncestor else { return false }
        return anchor.bounds.contains(anchor.convert(location, from: nil))
    }
}

/// The row's place for `MiddleClickWatcher`: an empty view behind the row
/// that takes no clicks itself.
struct MiddleClickAnchor: NSViewRepresentable {
    let watcher: MiddleClickWatcher

    func makeNSView(context: Context) -> NSView {
        let view = PassThroughView()
        watcher.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        watcher.anchor = view
    }

    private final class PassThroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
