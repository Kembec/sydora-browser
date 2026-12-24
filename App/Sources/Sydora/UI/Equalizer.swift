import AppKit
import SwiftUI

/// Four bars that dance while something plays and rest when it pauses.
///
/// Sydora: Core Animation moves them, in the window server. A SwiftUI
/// timeline redrew them on the main thread 30 times a second, in the sidebar
/// of every window, for as long as anything played.
struct Equalizer: View {
    let playing: Bool
    let color: Color

    var body: some View {
        EqualizerBars(playing: playing, color: NSColor(color))
            .frame(width: EqualizerView.size.width, height: EqualizerView.size.height)
            .opacity(playing ? 0.85 : 0.45)
            .accessibilityElement()
            .accessibilityLabel(playing ? "Spielt" : "Pausiert")
    }
}

private struct EqualizerBars: NSViewRepresentable {
    let playing: Bool
    let color: NSColor

    func makeNSView(context: Context) -> EqualizerView { EqualizerView() }

    func updateNSView(_ view: EqualizerView, context: Context) {
        view.color = color
        view.playing = playing
    }
}

final class EqualizerView: NSView {
    /// How fast each bar goes, in radians a second.
    private static let speeds: [Double] = [2.6, 3.7, 3.1, 4.3]
    private static let bar = CGSize(width: 2.5, height: 12)
    private static let gap: CGFloat = 2
    static let size = CGSize(width: bar.width * 4 + gap * 3, height: bar.height)

    private let bars = speeds.map { _ in CALayer() }

    var color = NSColor.white {
        didSet { if color != oldValue { bars.forEach { $0.backgroundColor = color.cgColor } } }
    }
    var playing = false {
        didSet { if playing != oldValue { animate() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for (index, bar) in bars.enumerated() {
            bar.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
            bar.backgroundColor = color.cgColor
            bar.cornerRadius = Self.bar.width / 2
            bar.position = CGPoint(x: CGFloat(index) * (Self.bar.width + Self.gap) + Self.bar.width / 2, y: Self.bar.height / 2)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.bar.width, height: Self.bar.height * 0.25)
            layer?.addSublayer(bar)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    // Clicks go to the player's row under it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// A layer loses its animations while its view is in no window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animate()
    }

    private func animate() {
        for (index, bar) in bars.enumerated() {
            bar.removeAnimation(forKey: "dance")
            guard playing, window != nil else { continue }
            let speed = Self.speeds[index]
            let dance = CAKeyframeAnimation(keyPath: "bounds.size.height")
            // |sin| repeats after half a turn.
            dance.values = (0...24).map { step in
                Self.bar.height * (0.3 + 0.7 * abs(sin(Double(step) / 24 * .pi + Double(index) * 1.3)))
            }
            dance.duration = .pi / speed
            dance.repeatCount = .infinity
            // Enough for bars this small, and half the work of 60.
            dance.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            bar.add(dance, forKey: "dance")
        }
    }
}
