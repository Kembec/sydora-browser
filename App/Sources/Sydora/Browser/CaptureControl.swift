import AVFoundation
import Foundation
import Observation
import SydoraCapture

/// What the capture control shows and says in each state. Pure, so it is
/// tested without a window. Strings are the German source keys (through `L`).
/// The symbol, the tooltip and the VoiceOver name describe the same action
/// and change together (sydora/docs/INTERACTION.md).
enum CaptureControl {
    enum Phase: Equatable { case idle, capturing, failed }

    static func phase(of state: CaptureState) -> Phase {
        switch state {
        case .ready: .idle
        case .capturing, .paused, .finishing: .capturing
        case .failed: .failed
        }
    }

    static func symbol(_ phase: Phase) -> String {
        phase == .capturing ? "mic.fill" : "mic"
    }

    /// Untranslated tooltip; VoiceOver reads it without the shortcut.
    static func help(_ phase: Phase) -> String {
        switch phase {
        case .idle: "Aufnahme starten (⌥⌘A)"
        case .capturing: "Aufnahme läuft. Zum Stoppen klicken (⌥⌘A)"
        case .failed: "Aufnahme beendet, Mikrofon oder Speicher nicht verfügbar. Erneut starten (⌥⌘A)"
        }
    }

    static let menuTitle = "Aufnahme starten oder stoppen"

    /// Private windows never capture: nothing of them may reach the disk.
    static let privateHelp = "In privaten Fenstern wird nicht aufgenommen"
}

/// One audio capture for the whole app, driven only by the person: nothing
/// here starts on its own, and the system's microphone prompt is never
/// skipped or hidden. The panel and the window do not own the capture:
/// closing them leaves it running; only stop (or quitting) releases it.
@MainActor @Observable
final class CaptureController {
    static let shared = CaptureController()

    private(set) var phase = CaptureControl.Phase.idle
    @ObservationIgnored private var recorder: CaptureRecorder?
    @ObservationIgnored private var requesting = false

    var isCapturing: Bool { phase == .capturing }

    /// The control and ⌥⌘A both land here. Stopping works from any window;
    /// starting needs a regular (non-private) window with a profile.
    func toggle(profileID: String, isPrivate: Bool) {
        if isCapturing { stop() } else { start(profileID: profileID, isPrivate: isPrivate) }
    }

    func start(profileID: String, isPrivate: Bool) {
        guard !isCapturing, !requesting, !isPrivate, !profileID.isEmpty else { return }
        let source = MicrophoneSource()
        switch source.authorize() {
        case .granted:
            begin(source: source, profileID: profileID)
        case .notDetermined:
            // The system asks; whatever the answer, it is visible to the person.
            requesting = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    self.requesting = false
                    if granted { self.begin(source: source, profileID: profileID) } else { self.phase = .failed }
                }
            }
        case .denied:
            phase = .failed
        }
    }

    func stop() {
        guard let recorder else { return }
        try? recorder.stop()
        refresh()
        if !recorder.holdsResources { self.recorder = nil }
    }

    /// Quitting releases everything (no capture survives the app).
    func releaseForTermination() { stop() }

    private func begin(source: MicrophoneSource, profileID: String) {
        // A capture belongs to the profile of the window that started it.
        guard let profile = try? CaptureProfile(id: profileID) else { phase = .failed; return }
        let root = AppPaths.support.appendingPathComponent("Captures", isDirectory: true)
        let recorder = CaptureRecorder(root: root)
        self.recorder = recorder
        do { try recorder.start(source: source, profile: profile) } catch { phase = .failed; self.recorder = nil; return }
        refresh()
        watch(recorder)
    }

    private func refresh() { if let recorder { phase = CaptureControl.phase(of: recorder.state) } else { phase = .idle } }

    /// A capture that ends by itself (source lost, disk full, limit reached)
    /// shows up as a state change on the control; polled lightly while active.
    private func watch(_ recorder: CaptureRecorder) {
        Task { @MainActor [weak self, weak recorder] in
            while let self, let recorder, self.recorder === recorder, recorder.state.isActive {
                try? await Task.sleep(for: .seconds(1))
                self.refresh()
            }
            self?.refresh()
        }
    }
}
