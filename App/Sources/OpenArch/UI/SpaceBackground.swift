import AppKit

/// A space's theme drawn as Arc draws it, back to front: the window's blur
/// (the desktop behind it, frosted), white or black, the colors at
/// 0.2 + 0.55 × intensity, and the grain. Behind the sidebar and around the
/// pages, and behind the floating sidebar and Little OpenArch's bar.
@MainActor
final class SpaceBackgroundView: NSView {
    /// The desktop, frosted; shown while the window is in front.
    let blur = NSVisualEffectView()
    private let underlay = NSView()
    private let colors = NSView()
    private let grain = GrainView()
    /// The page's own color over everything else, while the frame takes it
    /// (sidebar hidden): see PageColor.
    private let pageFill = NSView()
    /// macOS 26's Liquid Glass sheet in the glass look, between the blur and
    /// the colors.
    private(set) var glassSheet: NSView?

    private(set) var theme: SpaceTheme?
    private var renderedSize = CGSize.zero
    /// What is drawn now (self-test): the colors' opacity, the underlay's,
    /// and the grain.
    private(set) var colorOpacity: Double = 0
    private(set) var underlayOpacity: Double = 0
    var grainAmount: Double { grain.isHidden ? 0 : grain.amount }
    /// The page color the frame shows now, if any (self-test).
    private(set) var pageColor: NSColor?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        blur.material = .underWindowBackground
        blur.blendingMode = .behindWindow
        // Glass in front or not: macOS would flatten an inactive window's
        // blur to plain gray (with Settings in front, for instance).
        blur.state = .active
        for view in [underlay, colors, pageFill] {
            view.wantsLayer = true
            view.layer?.actions = ["contents": NSNull(), "opacity": NSNull(), "backgroundColor": NSNull()]
        }
        colors.layer?.contentsGravity = .resize
        addSubview(blur)
        addSubview(underlay)
        addSubview(colors)
        addSubview(grain)
        pageFill.isHidden = true
        addSubview(pageFill)
    }

    required init?(coder: NSCoder) { fatalError() }

    // Clicks go to whatever lies under it in its window.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setGlassSheet(_ sheet: NSView?) {
        glassSheet?.removeFromSuperview()
        glassSheet = sheet
        if let sheet { addSubview(sheet, positioned: .above, relativeTo: underlay) }
    }

    var cornerRadius: CGFloat = 0 {
        didSet {
            layer?.cornerRadius = cornerRadius
            layer?.cornerCurve = .continuous
        }
    }

    /// |active|: the window is in front, so the desktop shows through and
    /// the grain is at full strength. |glassTint|: the glass look, with this
    /// much of the colors over the glass and no white or black under them.
    /// Behind other windows the glass goes, as in Arc: the theme lies flat
    /// on white or black, so a window in back is told apart at a glance.
    func apply(_ theme: SpaceTheme, active: Bool, glassTint: Double? = nil) {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let glass = glassTint != nil && active
        if let wasActive = lastActive, wasActive != active, window != nil {
            // Fade between the two looks rather than jump.
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.18
            layer?.add(fade, forKey: "activeFade")
        }
        lastActive = active
        if theme != self.theme || renderedSize != bounds.size {
            self.theme = theme
            renderColors()
        }
        underlay.layer?.backgroundColor = theme.underlay.nsColor.cgColor
        // Arc lets a little of the desktop through while the window is in
        // front, and none once it is not.
        underlayOpacity = glass ? 0 : (active && !reduced ? (theme.isDark ? 0.8 : 0.86) : 1)
        underlay.alphaValue = underlayOpacity
        glassSheet?.isHidden = !glass
        blur.isHidden = (!glass && underlayOpacity >= 1) || glassSheet.map { !$0.isHidden } == true
        colorOpacity = glass ? (glassTint ?? 0) : theme.layerOpacity
        colors.alphaValue = colorOpacity
        grain.amount = theme.grainAmount(active: active)
    }
    private var lastActive: Bool?

    /// Shows |color| solid over the theme and the glass, or the theme again
    /// with nil. A change fades unless the Mac asks for less motion.
    func setPageColor(_ color: NSColor?) {
        guard color?.hexString != pageColor?.hexString else { return }
        if window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.18
            layer?.add(fade, forKey: "pageColorFade")
        }
        pageColor = color
        pageFill.isHidden = color == nil
        pageFill.layer?.backgroundColor = color?.cgColor
    }

    private func renderColors() {
        guard let theme else { return }
        renderedSize = bounds.size
        colors.layer?.contents = theme.layerImage(for: bounds.size.width > 0 ? bounds.size : CGSize(width: 1, height: 1))
    }

    override func layout() {
        super.layout()
        for view in [blur, underlay, colors, grain, pageFill] { view.frame = bounds }
        glassSheet?.frame = bounds
        // The diagonal stays at 45° when the window changes shape; redraw
        // once it has really changed.
        if let theme, abs(bounds.width / max(1, bounds.height) - renderedSize.width / max(1, renderedSize.height)) > 0.02 {
            self.theme = theme
            renderColors()
        }
    }
}
