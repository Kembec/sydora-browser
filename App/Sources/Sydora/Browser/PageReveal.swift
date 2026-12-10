import AppKit

/// Sydora: how pages come into view (sydora/docs/EXPERIENCE.md).
///
/// - A space switch fades the window (its colors, the sidebar and its
///   pages) from one space to the next, instead of cutting from one to the
///   other.
/// - A tab waking from sleep shows its last picture at once, where its page
///   will be, and the live page takes its place with a fade once it has
///   loaded (or after `wakeCap`), instead of an empty area while it reloads.
///
/// Two kinds of page: a Chromium page is a view in Sydora's own window (its
/// `window` is that window), a WebKit page a borderless child window of its
/// own. Only a page's own window is ever faded: fading Sydora's window
/// faded everything, and one left at 0 stayed invisible (2026-12-09). A
/// Chromium page fades with the window's own transition, and its waking
/// picture lies over it and fades out. Every window faded is set opaque
/// again through the reference kept when it was faded, never looked up
/// again: a hidden page has no window to look up.
///
/// Every fade is Core Animation's, run by the render server: nothing runs
/// per frame on the main thread and no timer stays alive (one delayed call
/// per waking tab, for the cap). Fades move nothing, so they stay under
/// Reduce Motion.
@MainActor
final class PageReveal {
    /// The longest a waking tab's picture stands in for its page.
    static let wakeCap: TimeInterval = 1.2

    private unowned let root: NSView
    /// A WebKit page's picture lies just above this view (the empty page
    /// area), under the sidebar, the focus ring, the loading line and its
    /// page's window; a Chromium page's lies on top, over its page's view.
    weak var floor: NSView?
    private var covers: [ObjectIdentifier: Cover] = [:]
    /// The pages the next layout shows fade in (a space switch).
    private var fadesNextPages = false

    private struct Cover {
        weak var tab: Item?
        let view: NSView
        /// The page's own window, hidden under the picture; nil for a page
        /// that lies under it.
        weak var page: NSWindow?
    }

    init(root: NSView) {
        self.root = root
        // The space fade is a transition on the root view's layer.
        root.wantsLayer = true
    }

    /// Call before the window shows another space.
    func spaceWillChange() {
        guard root.window?.isVisible == true, let layer = root.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Motion.Token.spaceChange.duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        // Core Animation keeps a transition under kCATransition, whatever key.
        layer.add(fade, forKey: kCATransition)
        // Only the pages this switch shows: it shows them before the run
        // loop turns.
        fadesNextPages = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.fadesNextPages = false }
        }
    }

    /// Call once |shown| (tabs that were not visible before) are laid out
    /// at |frames| (the root view's coordinates).
    func didShow(_ shown: [(tab: Item, frame: NSRect)], cornerRadius: CGFloat) {
        let fades = fadesNextPages
        fadesNextPages = false
        guard root.window?.isVisible == true else { return }
        for (tab, frame) in shown {
            guard tab.pane?.isVisible == true else { continue }
            let page = ownWindow(tab)
            if tab.isWaking, let picture = tab.snapshot {
                cover(tab, with: picture, frame: frame, cornerRadius: cornerRadius, page: page)
                page?.alphaValue = 0
                after(Self.wakeCap) { [weak self, weak tab] in
                    guard let self, let tab else { return }
                    self.reveal(tab)
                }
            } else if fades, let page {
                // A Chromium page fades with the window's transition.
                page.alphaValue = 0
                Motion.run(.spaceChange) { _ in page.animator().alphaValue = 1 }
            }
        }
    }

    /// The tab has loaded (or the cap is over): its live page takes the
    /// place of its picture.
    func reveal(_ tab: Item) {
        guard let cover = covers.removeValue(forKey: ObjectIdentifier(tab)) else { return }
        let view = cover.view
        Motion.run(.spaceChange, { _ in
            if let page = cover.page {
                page.animator().alphaValue = 1
            } else {
                view.animator().alphaValue = 0
            }
        }, completion: {
            cover.page?.alphaValue = 1
            view.removeFromSuperview()
        })
    }

    /// The page |tab| leaves on a space switch stays under the arriving one
    /// until that has faded in, so the switch never shows an empty area;
    /// with no page arriving, it fades out (a Chromium page with the
    /// window). Then it is hidden, unless it was shown again meanwhile.
    /// Returns false when the caller hides it now.
    func hideAfterSwitch(_ tab: Item, arriving: Bool, isShown: @escaping @MainActor () -> Bool) -> Bool {
        guard fadesNextPages, root.window?.isVisible == true, tab.pane?.isVisible == true else { return false }
        let page = ownWindow(tab)
        if !arriving && page == nil { return false }
        let finish: @MainActor () -> Void = { [weak tab] in
            if let tab, !isShown() { tab.pane?.hide() }
            page?.alphaValue = 1
        }
        if arriving {
            after(Motion.Token.spaceChange.duration, finish)
        } else if let page {
            Motion.run(.spaceChange, { _ in page.animator().alphaValue = 0 }, completion: finish)
        }
        return true
    }

    /// The tab left the window: no picture of it stays, its page is opaque
    /// again for wherever it shows next.
    func forget(_ tab: Item) {
        if let cover = covers.removeValue(forKey: ObjectIdentifier(tab)) {
            cover.view.removeFromSuperview()
            cover.page?.alphaValue = 1
        }
        ownWindow(tab)?.alphaValue = 1
    }

    /// Keeps a picture where its page is while the window resizes.
    func place(_ tab: Item, frame: NSRect) {
        covers[ObjectIdentifier(tab)]?.view.frame = frame
    }

    /// For the self-test.
    func isCovering(_ tab: Item) -> Bool { covers[ObjectIdentifier(tab)] != nil }
    var isFadingSpace: Bool { root.layer?.animation(forKey: kCATransition) is CATransition }
    var diagnosis: String { "visible \(root.window?.isVisible == true), layer \(root.layer != nil)" }

    /// The window that is |tab|'s page alone (a WebKit page), never
    /// Sydora's window, which a Chromium page names as its own.
    private func ownWindow(_ tab: Item) -> NSWindow? {
        guard let window = tab.pane?.window, window !== root.window else { return nil }
        return window
    }

    private func cover(_ tab: Item, with picture: NSImage, frame: NSRect, cornerRadius: CGFloat, page: NSWindow?) {
        if let old = covers.removeValue(forKey: ObjectIdentifier(tab)) {
            old.view.removeFromSuperview()
        }
        let view = NSView(frame: frame)
        view.wantsLayer = true
        view.layer?.contents = picture.cgImage(forProposedRect: nil, context: nil, hints: nil)
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor.white.cgColor
        if page != nil {
            root.addSubview(view, positioned: .above, relativeTo: floor)
        } else {
            // Over the page's view, which went on top when it showed.
            root.addSubview(view, positioned: .above, relativeTo: nil)
        }
        covers[ObjectIdentifier(tab)] = Cover(tab: tab, view: view, page: page)
    }
}
