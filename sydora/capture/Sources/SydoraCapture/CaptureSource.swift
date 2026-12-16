import Foundation

public enum CaptureSourceKind: String, Sendable { case microphone, synthetic }

public enum CaptureAuthorization: Sendable { case granted, denied, notDetermined }

@MainActor
public protocol CaptureSourceSink: AnyObject {
    func didCapture(_ samples: [Int16])
    func sourceDidDisappear()
}

/// An explicit audio source. Asking the person for permission is the UI's
/// job; `authorize()` only reports the current state.
@MainActor
public protocol AudioCaptureSource: AnyObject {
    var kind: CaptureSourceKind { get }
    var sampleRate: Int { get }
    var isRunning: Bool { get }
    func authorize() -> CaptureAuthorization
    func start(sink: CaptureSourceSink) throws
    func stop()
}
