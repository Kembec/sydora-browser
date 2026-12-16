import Foundation

/// Deterministic source for tests: nothing runs on its own; the test pushes
/// frames with `emit` and can make the source vanish with `disappear`.
@MainActor
public final class SyntheticSource: AudioCaptureSource {
    public let kind = CaptureSourceKind.synthetic
    public let sampleRate: Int
    public private(set) var isRunning = false
    public var authorization: CaptureAuthorization
    private weak var sink: CaptureSourceSink?
    private var phase = 0

    public init(sampleRate: Int = 1000, authorization: CaptureAuthorization = .granted) {
        self.sampleRate = sampleRate
        self.authorization = authorization
    }

    public func authorize() -> CaptureAuthorization { authorization }

    public func start(sink: CaptureSourceSink) throws {
        guard authorization == .granted else { throw CaptureError.permissionDenied }
        self.sink = sink
        isRunning = true
    }

    public func stop() {
        isRunning = false
        sink = nil
    }

    public func emit(frames: Int) {
        guard isRunning, frames > 0 else { return }
        let samples = (0..<frames).map { index in Int16(truncatingIfNeeded: (phase + index) % 32000) }
        phase += frames
        sink?.didCapture(samples)
    }

    public func emit(seconds: Double) { emit(frames: Int(seconds * Double(sampleRate))) }

    public func disappear() {
        guard isRunning else { return }
        isRunning = false
        let target = sink
        sink = nil
        target?.sourceDidDisappear()
    }
}
