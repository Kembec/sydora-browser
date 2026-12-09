import AppKit

/// Sydora: how pages come into view (sydora/docs/EXPERIENCE.md).
///
/// - A space switch fades the window (its colors and the sidebar) from one
///   space to the next, and the new space's page in over it, instead of
///   cutting from one to the other.
/// - A tab waking from sleep shows its last picture at once, where its page
///   will be, and the live page fades in over it once it has loaded (or
///   after `wakeCap`), instead of an empty area while it reloads.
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
    /// Pictures lie just above this view (the empty page area), under the
    /// sidebar, the focus ring and the loading line; on top until it is set.
    weak var floor: NSView?
    private var covers: [ObjectIdentifier: Cover] = [:]
    /// The pages the next layout shows fade in (a space switch).
    private var fadesNextPages = false

    private struct Cover {
        weak var tab: Item?
        let view: NSView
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
            guard let page = tab.pane?.window else { continue }
            if tab.isWaking, let picture = tab.snapshot {
                cover(tab, with: picture, frame: frame, cornerRadius: cornerRadius)
                page.alphaValue = 0
                after(Self.wakeCap) { [weak self, weak tab] in
                    guard let self, let tab else { return }
                    self.reveal(tab)
                }
            } else if fades {
                page.alphaValue = 0
                fadeIn(page)
            }
        }
    }

    /// The tab has loaded (or was hidden, slept or closed): its live page
    /// takes the place of its picture.
    func reveal(_ tab: Item) {
        guard let cover = covers.removeValue(forKey: ObjectIdentifier(tab)) else { return }
        if let page = tab.pane?.window, page.alphaValue < 1 {
            fadeIn(page) { cover.view.removeFromSuperview() }
        } else {
            cover.view.removeFromSuperview()
        }
    }

    /// The page |tab| leaves on a space switch stays under the arriving one
    /// until that has faded in, so the switch never shows an empty area;
    /// with no page arriving, it fades out. Then it is hidden, unless it was
    /// shown again meanwhile. Returns false when the caller hides it now.
    func hideAfterSwitch(_ tab: Item, arriving: Bool, isShown: @escaping @MainActor () -> Bool) -> Bool {
        guard fadesNextPages, root.window?.isVisible == true, let page = tab.pane?.window, page.isVisible else {
            return false
        }
        let finish: @MainActor () -> Void = { [weak tab] in
            guard let tab else { return }
            if !isShown() { tab.pane?.hide() }
            tab.pane?.window?.alphaValue = 1
        }
        if arriving {
            after(Motion.Token.spaceChange.duration, finish)
        } else {
            Motion.run(.spaceChange, { _ in page.animator().alphaValue = 0 }, completion: finish)
        }
        return true
    }

    /// The tab left the window: no picture of it stays, its page is opaque
    /// again for wherever it shows next.
    func forget(_ tab: Item) {
        covers.removeValue(forKey: ObjectIdentifier(tab))?.view.removeFromSuperview()
        tab.pane?.window?.alphaValue = 1
    }

    /// Keeps a picture where its page is while the window resizes.
    func place(_ tab: Item, frame: NSRect) {
        covers[ObjectIdentifier(tab)]?.view.frame = frame
    }

    /// For the self-test.
    func isCovering(_ tab: Item) -> Bool { covers[ObjectIdentifier(tab)] != nil }
    var isFadingSpace: Bool { root.layer?.animation(forKey: kCATransition) is CATransition }
    var diagnosis: String { "visible \(root.window?.isVisible == true), layer \(root.layer != nil)" }

    private func cover(_ tab: Item, with picture: NSImage, frame: NSRect, cornerRadius: CGFloat) {
        covers.removeValue(forKey: ObjectIdentifier(tab))?.view.removeFromSuperview()
        let view = NSView(frame: frame)
        view.wantsLayer = true
        view.layer?.contents = picture.cgImage(forProposedRect: nil, context: nil, hints: nil)
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor.white.cgColor
        root.addSubview(view, positioned: .above, relativeTo: floor)
        covers[ObjectIdentifier(tab)] = Cover(tab: tab, view: view)
    }

    private func fadeIn(_ page: NSWindow, completion: (@MainActor () -> Void)? = nil) {
        Motion.run(.spaceChange, { _ in page.animator().alphaValue = 1 }, completion: completion)
    }
}
