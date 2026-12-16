import SwiftUI

/// The capture control in the sidebar's top bar: one icon button; while a
/// capture runs, a small static dot is part of the control. No counter, no
/// banner, no animation. Name and tooltip change with the state.
struct CaptureControlButton: View {
    let browser: BrowserWindowController
    private let capture = CaptureController.shared

    var body: some View {
        let phase = capture.phase
        let help = CaptureControl.help(phase)
        IconButton(symbol: CaptureControl.symbol(phase), help: help) {
            capture.toggle(profileID: browser.state.space.profileID)
        }
        .overlay(alignment: .topTrailing) {
            if phase != .idle {
                Circle().fill(phase == .capturing ? Color.red : Color.orange)
                    .frame(width: 6, height: 6).offset(x: -3, y: 3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
