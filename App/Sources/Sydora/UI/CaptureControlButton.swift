import SwiftUI

/// The capture control in the sidebar's top bar: one icon button; while a
/// capture runs, a small static dot is part of the control. No counter, no
/// banner, no animation. Name and tooltip change with the state.
struct CaptureControlButton: View {
    let browser: BrowserWindowController
    private let capture = CaptureController.shared

    /// The static dot: red while capturing, orange when a capture ended by
    /// itself or cannot start. Also drawn on the sidebar toggle when the bar
    /// has no room for this button.
    static func dot(_ phase: CaptureControl.Phase) -> Color? {
        switch phase {
        case .idle: nil
        case .capturing: .red
        case .failed, .denied, .ended: .orange
        }
    }

    var body: some View {
        let phase = capture.phase
        let blocked = browser.isPrivate && !capture.isCapturing
        let help = blocked ? CaptureControl.privateHelp : CaptureControl.help(phase)
        IconButton(symbol: CaptureControl.symbol(phase), help: help) {
            capture.toggle(profileID: browser.state.space.profileID, isPrivate: browser.isPrivate)
        }
        .disabled(blocked)
        .overlay(alignment: .topTrailing) {
            if let color = Self.dot(phase) {
                Circle().fill(color)
                    .frame(width: 6, height: 6).offset(x: -3, y: 3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
