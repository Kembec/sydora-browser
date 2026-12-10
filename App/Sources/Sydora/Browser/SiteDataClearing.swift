import Foundation
import Observation

/// Clearing a site's cookies and storage (Site Control Center), with the
/// guarantees of sydora/docs/INTERACTION.md:
///
/// - One request per profile and origin at a time: a second click, a second
///   window or a reopened popover joins the running one instead of sending
///   another (0 duplicate equivalent requests).
/// - "Cleared" only after the engine confirms it; a failure, or no answer
///   within `timeout`, is a failure the user can read and retry (clearing
///   twice is harmless).
/// - Results are kept per key, so a different profile or origin never shows
///   another one's result. Bounded: the last `keep` results.
///
/// Nothing runs while nobody clears: no timer, observer or task besides the
/// one-shot timeout of a request in flight.
@MainActor
@Observable
final class SiteDataClearing {
    enum Phase: Equatable { case clearing, cleared, failed }

    static let shared = SiteDataClearing()
    /// How long to wait for the engine (a var only for the self-test).
    static var timeout: TimeInterval = 15
    static let keep = 32

    private(set) var phases: [String: Phase] = [:]
    @ObservationIgnored private var order: [String] = []
    /// Requests actually sent (self-test).
    @ObservationIgnored private(set) var sent = 0

    static func key(origin: String, profile: String) -> String { "\(profile)\n\(origin)" }

    func phase(_ key: String) -> Phase? { phases[key] }

    /// Starts clearing |key| unless it is already being cleared (then false,
    /// and nothing is sent). |perform| sends the request and reports whether
    /// the engine confirmed it; |done| runs once, with the outcome.
    @discardableResult
    func clear(_ key: String, perform: (@escaping @MainActor (Bool) -> Void) -> Void,
               done: @escaping @MainActor (Phase) -> Void = { _ in }) -> Bool {
        guard phases[key] != .clearing else { return false }
        set(key, .clearing)
        sent += 1
        let request = Request()
        let finish: @MainActor (Bool) -> Void = { [weak self] confirmed in
            guard !request.finished else { return }  // the answer or the timeout, once
            request.finished = true
            let phase: Phase = confirmed ? .cleared : .failed
            self?.set(key, phase)
            done(phase)
        }
        perform(finish)
        after(Self.timeout) { finish(false) }
        return true
    }

    /// Forgets a finished result (the popover that asked closed).
    func forget(_ key: String) {
        guard let phase = phases[key], phase != .clearing else { return }
        phases[key] = nil
        order.removeAll { $0 == key }
    }

    private func set(_ key: String, _ phase: Phase) {
        phases[key] = phase
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > Self.keep, let oldest = order.first(where: { phases[$0] != .clearing }) {
            phases[oldest] = nil
            order.removeAll { $0 == oldest }
        }
    }

    private final class Request { var finished = false }
}
