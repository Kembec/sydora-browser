import AppKit
import SwiftUI

/// Sydora's motion language (sydora/docs/EXPERIENCE.md): a few tokens, one
/// per kind of interaction, used by SwiftUI and AppKit alike.
///
/// - Movement serves orientation (where something came from, where it
///   went), never decoration. A frequent action may have no animation.
/// - Every animation can be interrupted: a new intent replaces the value
///   being animated; nothing is queued behind an older transition.
/// - With Reduce Motion, tokens that *move* things apply at once; fades and
///   colour changes stay (they do not move anything).
/// - No token repeats: nothing here keeps a timer or a display link alive.
extension Motion.Token {
    /// A row's highlight following the selection.
    static let selection = Self(duration: 0.10, moves: false, curve: .easeOut)
    /// Hover highlights, small buttons appearing.
    static let hover = Self(duration: 0.12, moves: false, curve: .easeOut)
    /// Popovers, menus and floating panels appearing.
    static let popover = Self(duration: 0.16, moves: true, curve: .easeOut)
    /// The sidebar sliding in or out, folders opening.
    static let sidebar = Self(duration: 0.20, moves: true, curve: .easeOut)
    /// One space giving way to another (swipe released).
    static let workspace = Self(duration: 0.26, moves: true, curve: .spring(bounce: 0.12))
    /// One space's colors, sidebar and page fading into the next's; a
    /// waking tab's live page fading in over its picture.
    static let spaceChange = Self(duration: 0.20, moves: false, curve: .easeOut)
    /// Progress filling up, a status fading out.
    static let progress = Self(duration: 0.25, moves: false, curve: .easeOut)
}

@MainActor
enum Motion {
    struct Token: Sendable {
        let duration: Double
        /// It moves or scales something (Reduce Motion turns it off).
        let moves: Bool
        let curve: Curve
    }

    enum Curve: Sendable {
        case easeOut
        /// A short spring that settles without overshooting much; for things
        /// the fingers let go of.
        case spring(bounce: Double)
    }

    /// For the self-test; nil follows the system setting.
    static var reduceMotionOverride: Bool?

    static var reduceMotion: Bool {
        reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// The SwiftUI animation for |token|, or nil to apply the change at once.
    static func animation(_ token: Token, delay: Double = 0) -> Animation? {
        if token.moves && reduceMotion { return nil }
        let animation: Animation = switch token.curve {
        case .easeOut: .easeOut(duration: token.duration)
        case let .spring(bounce): .spring(duration: token.duration, bounce: bounce)
        }
        return delay > 0 ? animation.delay(delay) : animation
    }

    /// Applies |changes| with |token|'s animation (or at once).
    static func perform<Result>(_ token: Token, _ changes: () throws -> Result) rethrows -> Result {
        try withAnimation(animation(token), changes)
    }

    /// AppKit: animates what |changes| sets through `animator()`, or sets it
    /// at once under Reduce Motion.
    static func run(_ token: Token, _ changes: @escaping (NSAnimationContext) -> Void,
                    completion: (@MainActor () -> Void)? = nil) {
        let still = token.moves && reduceMotion
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = still ? 0 : token.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            changes(context)
        }, completionHandler: completion.map { done in { MainActor.assumeIsolated { done() } } })
    }
}
