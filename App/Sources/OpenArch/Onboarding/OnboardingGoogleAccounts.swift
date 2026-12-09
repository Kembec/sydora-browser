import AppKit
import OpenArchLocalization
import OpenArchCore

/// "Mit Google anmelden" for one profile: Google's sign-in page in a small
/// window of that profile, so the login lands in its cookies. It closes by
/// itself once Google shows the account page.
@MainActor
final class GoogleSignInWindow: NSObject, NSWindowDelegate, OACPaneDelegate {
    static let signInURL = "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fmyaccount.google.com%2F"

    private let window: NSWindow
    private let pane: OACPane
    private var closed = false
    var onClose: (() -> Void)?
    /// Google showed the account page: the sign-in in this profile worked.
    /// Known locally, without asking Google which account it was.
    private(set) var signedIn = false

    init(profile: Profile, over parent: NSWindow) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        pane = OACPane(profile: profile.chromium, url: Self.signInURL)
        super.init()
        window.title = L("Bei Google anmelden · %@", profile.name)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = parent.level
        let frame = parent.frame
        window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
        pane.delegate = self
        pane.toolbarVisible = false
        pane.activatesOnShow = !AppPaths.isSelfTest
        window.makeKeyAndOrderFront(nil)
        pane.show(in: window, frame: window.contentView?.bounds ?? .zero)
    }

    func close() {
        guard !closed else { return }
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        pane.delegate = nil
        pane.close()
        onClose?()
    }

    func pane(_ pane: OACPane, addressDidChange url: String) {
        if URL(string: url)?.host == "myaccount.google.com" {
            signedIn = true
            close()
        }
    }

    // Google's own pop-ups (passkeys, another account) stay in this window.
    func pane(_ pane: OACPane, wantsNewTabWithURL url: String, background: Bool) {
        pane.loadURL(url)
    }
}
