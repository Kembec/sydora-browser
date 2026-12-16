import AVFoundation
import Foundation

/// The microphone through AVAudioEngine. It never asks for permission.
@MainActor
public final class MicrophoneSource: AudioCaptureSource {
    public let kind = CaptureSourceKind.microphone
    public let sampleRate = 16_000
    public private(set) var isRunning = false
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    /// Held weakly so the configuration-change observer captures only self.
    private weak var sink: CaptureSourceSink?

    public init() {}

    public func authorize() -> CaptureAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    public func start(sink: CaptureSourceSink) throws {
        guard authorize() == .granted else { throw CaptureError.permissionDenied }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: Double(sampleRate), channels: 1,
                                         interleaved: true),
              let converter = AVAudioConverter(from: input.outputFormat(forBus: 0), to: format)
        else { throw CaptureError.sourceUnavailable }
        input.installTap(onBus: 0, bufferSize: 4096, format: input.outputFormat(forBus: 0),
                         block: Self.makeTap(converter: converter, target: format, sink: sink))
        self.sink = sink
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                let sink = self.sink
                self.stop()
                sink?.sourceDidDisappear()
            }
        }
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            removeObserver()
            self.sink = nil
            throw CaptureError.sourceUnavailable
        }
        self.engine = engine
        isRunning = true
    }

    public func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        removeObserver()
        sink = nil
        isRunning = false
    }

    private func removeObserver() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// Built outside the MainActor: the block runs on the audio thread.
    private nonisolated static func makeTap(
        converter: AVAudioConverter, target: AVAudioFormat, sink: CaptureSourceSink
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        nonisolated(unsafe) let sink = sink
        let converter = converter
        return { buffer, _ in
            let ratio = target.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            nonisolated(unsafe) var consumed = false
            nonisolated(unsafe) let input = buffer
            _ = converter.convert(to: out, error: nil) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true
                status.pointee = .haveData
                return input
            }
            guard let data = out.int16ChannelData, out.frameLength > 0 else { return }
            let samples = Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
            nonisolated(unsafe) let target = sink
            Task { @MainActor in target.didCapture(samples) }
        }
    }
}
