import Foundation

/// Drives one capture at a time: source -> bounded segments -> verifiable manifest.
/// Layout: `<root>/<profile>/capture-<uuid>/segment-NNNN.pcm` + `capture.json`.
@MainActor
public final class CaptureRecorder: CaptureSourceSink {
    public private(set) var state: CaptureState = .ready
    public private(set) var lastDirectory: URL?
    public private(set) var lastManifest: CaptureManifest?

    private let root: URL
    private let configuration: CaptureConfiguration
    private let probe: StorageProbe
    private var source: AudioCaptureSource?
    private var writer: SegmentWriter?
    private var profile: CaptureProfile?
    private var session = ""

    public init(root: URL, configuration: CaptureConfiguration = CaptureConfiguration(),
                probe: StorageProbe = .system) {
        self.root = root
        self.configuration = configuration
        self.probe = probe
    }

    /// True while a source is running or a file is open; false at rest.
    public var holdsResources: Bool { (source?.isRunning ?? false) || writer?.isOpen == true }

    public func start(source: AudioCaptureSource, profile: CaptureProfile) throws {
        guard state.allows(.start) else { throw CaptureError.invalidTransition }
        guard source.authorize() == .granted else { return fail(.permissionDenied) }
        do {
            try prepareDirectories(profile: profile, rate: source.sampleRate)
            try writer?.checkStorage()
            try source.start(sink: self)
        } catch {
            discardEmptyDirectory()
            return fail(error as? CaptureError ?? .writeFailed("\(error)"))
        }
        self.source = source
        self.profile = profile
        state = .capturing
    }

    public func pause() throws {
        guard state.allows(.pause) else { throw CaptureError.invalidTransition }
        source?.stop()
        state = .paused
    }

    public func resume() throws {
        guard state.allows(.resume), let source else { throw CaptureError.invalidTransition }
        do { try source.start(sink: self) } catch {
            return finishWithError(error as? CaptureError ?? .sourceUnavailable)
        }
        state = .capturing
    }

    public func stop() throws {
        guard state.allows(.stop) else { throw CaptureError.invalidTransition }
        state = .finishing
        complete(reason: .stopped)
    }

    // MARK: sink

    public func didCapture(_ samples: [Int16]) {
        guard state == .capturing, let writer else { return }
        do {
            if try !writer.append(samples) { complete(reason: .limitReached) }
        } catch {
            finishWithError(error as? CaptureError ?? .writeFailed("\(error)"))
        }
    }

    public func sourceDidDisappear() {
        guard state.isActive, state != .finishing else { return }
        finishWithError(.sourceLost)
    }

    // MARK: internals

    private func prepareDirectories(profile: CaptureProfile, rate: Int) throws {
        let fm = FileManager.default
        session = UUID().uuidString.lowercased()
        let profileDir = root.appendingPathComponent(profile.id)
        let captureDir = profileDir.appendingPathComponent("capture-\(session)")
        try fm.createDirectory(at: captureDir, withIntermediateDirectories: true)
        for dir in [profileDir, captureDir] {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
        lastDirectory = captureDir
        writer = SegmentWriter(directory: captureDir,
                               framesPerSegment: configuration.secondsPerSegment * rate,
                               maxSegments: configuration.maxSegments,
                               minimumFreeBytes: configuration.minimumFreeBytes, probe: probe)
    }

    private func discardEmptyDirectory() {
        guard let dir = lastDirectory,
              (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.isEmpty == true
        else { return }
        try? FileManager.default.removeItem(at: dir)
        lastDirectory = nil
    }

    private func complete(reason: CaptureEndReason) {
        source?.stop()
        do {
            try writer?.close()
            try writeManifest(completed: true, reason: reason)
            releaseAll()
            state = .ready
        } catch {
            finishWithError(error as? CaptureError ?? .writeFailed("\(error)"))
        }
    }

    /// Error path: nothing is dropped silently; what reached the disk is
    /// listed in a manifest marked incomplete (best effort) and the error is state.
    private func finishWithError(_ error: CaptureError) {
        source?.stop()
        writer?.abandon()
        try? writeManifest(completed: false, reason: .failed)
        releaseAll()
        state = .failed(error)
    }

    private func fail(_ error: CaptureError) {
        releaseAll()
        state = .failed(error)
    }

    private func writeManifest(completed: Bool, reason: CaptureEndReason) throws {
        guard let writer, let profile, let source else { return }
        let manifest = CaptureManifest(
            profile: profile.id, session: session, source: source.kind.rawValue,
            sampleRate: source.sampleRate, totalFrames: writer.totalFrames,
            segments: writer.segments, completed: completed, endReason: reason)
        try manifest.write(to: writer.directory)
        lastManifest = manifest
    }

    private func releaseAll() {
        source?.stop()
        writer?.abandon()
        writer = nil
        source = nil
        profile = nil
    }
}
