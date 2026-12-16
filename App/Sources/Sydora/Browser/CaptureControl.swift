import AppKit
import AVFoundation
import Foundation
import Observation
import SydoraCapture
import SydoraLocalization

/// What the capture control shows and says in each state. Pure, so it is
/// tested without a window. Strings are the German source keys (through `L`).
/// The symbol, the tooltip and the VoiceOver name describe the same action
/// and change together (sydora/docs/INTERACTION.md).
enum CaptureControl {
    /// `ended`: the capture reached its maximum length and stopped by itself;
    /// `denied`: macOS refuses the microphone, so only Settings can help.
    enum Phase: Equatable { case idle, capturing, failed, denied, ended }

    static func phase(of state: CaptureState, endedBy reason: CaptureEndReason?) -> Phase {
        switch state {
        case .ready: reason == .limitReached ? .ended : .idle
        case .capturing, .paused, .finishing: .capturing
        case .failed(.permissionDenied): .denied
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
        case .denied: "Kein Zugriff auf das Mikrofon. Klicken öffnet die Systemeinstellungen"
        case .ended: "Aufnahme nach der Höchstdauer beendet. Erneut starten (⌥⌘A)"
        }
    }

    /// The View menu item says what ⌥⌘A does now; it is the state's home
    /// when the sidebar is hidden or in full screen.
    static let menuTitle = "Aufnahme starten"

    static func title(forMenu phase: Phase) -> String {
        phase == .capturing ? "Aufnahme stoppen" : menuTitle
    }

    /// What VoiceOver hears on every change, whether or not the control shows.
    static func announcement(_ phase: Phase) -> String {
        switch phase {
        case .idle: "Aufnahme gestoppt"
        case .capturing: "Aufnahme läuft"
        case .failed, .denied, .ended: help(phase)
        }
    }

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

    private(set) var phase = CaptureControl.Phase.idle {
        didSet { if phase != oldValue { publish() } }
    }
    @ObservationIgnored private var recorder: CaptureRecorder?
    @ObservationIgnored private var requesting = false

    var isCapturing: Bool { phase == .capturing }

    /// The control and ⌥⌘A both land here. Stopping works from any window;
    /// starting needs a regular (non-private) window with a profile.
    func toggle(profileID: String, isPrivate: Bool) {
        if isCapturing { stop() } else { start(profileID: profileID, isPrivate: isPrivate) }
    }

    func start(profileID: String, isPrivate: Bool) {
        // The profile is checked before the system is asked for anything.
        guard !isCapturing, !requesting, !isPrivate,
              let profile = try? CaptureProfile(browserProfile: profileID) else { return }
        let source = MicrophoneSource()
        switch source.authorize() {
        case .granted:
            begin(source: source, profile: profile)
        case .notDetermined:
            // The system asks; whatever the answer, it is visible to the person.
            requesting = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    self.requesting = false
                    if granted { self.begin(source: source, profile: profile) } else { self.phase = .denied }
                }
            }
        case .denied:
            phase = .denied
            Self.openMicrophoneSettings()
        }
    }

    func stop() {
        guard let recorder else { return }
        try? recorder.stop()
        refresh()
    }

    /// Quitting releases everything (no capture survives the app).
    func releaseForTermination() { stop() }

    private func begin(source: MicrophoneSource, profile: CaptureProfile) {
        let root = AppPaths.support.appendingPathComponent("Captures", isDirectory: true)
        let recorder = CaptureRecorder(root: root)
        self.recorder = recorder
        do { try recorder.start(source: source, profile: profile) } catch { refresh(); return }
        refresh()
        watch(recorder)
    }

    /// The phase follows the recorder; a recorder that holds nothing is let go.
    private func refresh() {
        guard let recorder else { return }
        phase = CaptureControl.phase(of: recorder.state, endedBy: recorder.lastManifest?.endReason)
        if !recorder.state.isActive, !recorder.holdsResources { self.recorder = nil }
    }

    /// A capture that ends by itself (source lost, disk full, limit reached)
    /// shows up as a state change on the control; polled lightly while active.
    private func watch(_ recorder: CaptureRecorder) {
        Task { @MainActor [weak self, weak recorder] in
            while let self, let recorder, self.recorder === recorder, recorder.state.isActive {
                try? await Task.sleep(for: .seconds(1))
                self.refresh()
            }
        }
    }

    /// The sidebar is not the only place the state lives: the View menu item
    /// changes title and check mark, and VoiceOver hears each change.
    private func publish() {
        if let item = Self.menuItem(in: NSApp.mainMenu) { _ = styled(item) }
        let text = Interaction.spokenLabel(L(CaptureControl.announcement(phase)))
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// The View menu item with the current title and check mark; the menu
    /// bar is rebuilt when a shortcut changes, and keeps the state then too.
    func styled(_ item: NSMenuItem) -> NSMenuItem {
        item.title = L(CaptureControl.title(forMenu: phase))
        item.state = phase == .capturing ? .on : .off
        return item
    }

    private static func menuItem(in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.action == #selector(AppDelegate.toggleCapture(_:)) { return item }
            if let found = menuItem(in: item.submenu) { return found }
        }
        return nil
    }

    private static func openMicrophoneSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        else { return }
        NSWorkspace.shared.open(url)
    }
}
