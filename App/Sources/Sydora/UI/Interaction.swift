import SwiftUI

/// Sydora's interaction contract for its own controls
/// (sydora/docs/INTERACTION.md): one place for what every small control
/// must do, whatever it looks like.
///
/// - A control says what it does before it is used: the symbol, the
///   tooltip and the name VoiceOver reads describe the same action, and
///   change together when the action changes (Reload ↔ Stop).
/// - It is easy to hit: the clickable area is at least
///   `minimumTarget` points on each side, even when the symbol is smaller.
/// - It answers at once: hover and pressed states are drawn by the style
///   from `configuration.isPressed`, with no timer and no animation loop.
/// - A press counts only when the pointer is released over the control
///   (dragging out cancels): it is a real `Button`, so AppKit's tracking
///   does this, and keyboard activation and VoiceOver come with it.
/// - Disabled shows no hover and runs nothing.
@MainActor
enum Interaction {
    /// The reference size of a desktop control, in points.
    static let referenceTarget: CGFloat = 28
    /// The smallest clickable area, in points, for the densest places.
    static let minimumTarget: CGFloat = 20

    /// The name VoiceOver reads for a control whose tooltip is |help|: its
    /// first line, without the shortcut in parentheses ("Neu laden (⌘R)" →
    /// "Neu laden"). The tooltip keeps the shortcut; VoiceOver users hear
    /// it from the menu bar.
    nonisolated static func spokenLabel(_ help: String) -> String {
        let line = help.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard line.hasSuffix(")"), let open = line.range(of: " (", options: .backwards) else {
            return line.trimmingCharacters(in: .whitespaces)
        }
        let inside = line[open.upperBound..<line.index(before: line.endIndex)]
        let isShortcut = inside.contains { "⌘⌃⌥⇧⎋↩︎".contains($0) } || inside == "Esc"
        return (isShortcut ? String(line[..<open.lowerBound]) : line).trimmingCharacters(in: .whitespaces)
    }
}

/// The button that reloads the page, or stops it while it loads: symbol,
/// tooltip and action always describe the same thing.
enum ReloadControl {
    static func symbol(loading: Bool) -> String { loading ? "xmark" : "arrow.clockwise" }
    /// Untranslated (German source string); views pass it through `L`.
    static func help(loading: Bool) -> String { loading ? "Laden stoppen" : "Neu laden (⌘R)" }
}

/// The look of a small control in each state; the behaviour is the same for
/// all (`Interaction`). Fills are colours so each surface keeps its own
/// appearance (a sidebar icon, Peek's white bar, a tile in a popover).
struct ControlButtonStyle: ButtonStyle {
    enum Outline { case rounded(CGFloat), continuous(CGFloat), circle }

    var outline: Outline = .rounded(6)
    /// The tile's size; nil keeps the label's own size.
    var width: CGFloat?
    var height: CGFloat?
    var rest: Color = .clear
    var hover: Color = Color.primary.opacity(0.1)
    var pressed: Color = Color.primary.opacity(0.18)
    /// Opacity of the whole control at rest, while hovered or pressed, and
    /// when disabled.
    var restOpacity: Double = 0.75
    var activeOpacity: Double?
    var disabledOpacity: Double = 0.3
    /// The outline is the clickable area. Off for a label that sets its own
    /// (`hitTarget`), which may be larger than what it draws.
    var outlineIsHitArea = true

    func makeBody(configuration: Configuration) -> some View {
        ControlButtonBody(configuration: configuration, style: self)
    }
}

private struct ControlButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let style: ControlButtonStyle
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let pressed = isEnabled && configuration.isPressed
        let hovered = isEnabled && hovering
        let fill = pressed ? style.pressed : (hovered ? style.hover : style.rest)
        let opacity = !isEnabled ? style.disabledOpacity
            : (pressed || hovered ? (style.activeOpacity ?? style.restOpacity) : style.restOpacity)
        let tile = configuration.label
            .frame(width: style.width, height: style.height)
            .background(shape.fill(fill))
        Group {
            if style.outlineIsHitArea { tile.contentShape(shape) } else { tile }
        }
        .opacity(opacity)
        .onHover { hovering = $0 }
    }

    private var shape: AnyShape {
        switch style.outline {
        case let .rounded(radius): AnyShape(RoundedRectangle(cornerRadius: radius))
        case let .continuous(radius): AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        case .circle: AnyShape(Circle())
        }
    }
}

extension View {
    /// Makes the clickable area at least |minimum| points on each side; the
    /// symbol keeps its size, centered. The control's frame grows with it:
    /// on macOS a click outside a view's frame does not reach it, even
    /// inside its content shape, and VoiceOver would report an area the
    /// pointer cannot hit (a shape padded out and the padding taken back,
    /// the first version of this, failed a real click 9 pt above a
    /// speaker's center: `--interaction-test --real-pointer`).
    func hitTarget(_ minimum: CGFloat = Interaction.minimumTarget, visual: CGFloat) -> some View {
        frame(minWidth: max(minimum, visual), minHeight: max(minimum, visual)).contentShape(Rectangle())
    }

    /// A view that a click activates through a gesture (so dragging,
    /// ⇧/⌘-selection and menus keep working) exposed as a button: name, role,
    /// selection and the press action for VoiceOver and other assistive
    /// clients. |children| `.contain` keeps buttons inside it reachable.
    func accessibleActivation(_ label: String, selected: Bool = false,
                              children: AccessibilityChildBehavior = .ignore,
                              action: @escaping () -> Void) -> some View {
        accessibilityElement(children: children)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, action)
    }
}
