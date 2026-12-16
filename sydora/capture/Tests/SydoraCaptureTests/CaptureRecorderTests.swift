import Foundation
import Testing
@testable import SydoraCapture

@MainActor
private struct Fixture {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("sydora-capture-\(UUID().uuidString)")
    let profile = try! CaptureProfile(id: "profile-1")

    func recorder(seconds: Int = 1, maxSegments: Int = 60,
                  probe: StorageProbe = StorageProbe { _ in .max }) -> CaptureRecorder {
        CaptureRecorder(root: root,
                        configuration: CaptureConfiguration(secondsPerSegment: seconds,
                                                            maxSegments: maxSegments,
                                                            minimumFreeBytes: 1000),
                        probe: probe)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int) ?? -1
    }
}

@MainActor
@Suite struct CaptureRecorderTests {
    @Test func durationAndSegmentCount() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource(sampleRate: 1000)
        let recorder = f.recorder()
        try recorder.start(source: source, profile: f.profile)
        source.emit(seconds: 2.5)
        try recorder.stop()
        let manifest = try #require(recorder.lastManifest)
        #expect(manifest.totalFrames == 2500)
        #expect(manifest.durationSeconds == 2.5)
        #expect(manifest.segments.count == 3)
        #expect(manifest.segments.map(\.frames) == [1000, 1000, 500])
        #expect(manifest.completed && manifest.endReason == .stopped)
    }

    @Test func transitions() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource()
        let recorder = f.recorder()
        #expect(recorder.state == .ready)
        #expect(throws: CaptureError.invalidTransition) { try recorder.pause() }
        #expect(throws: CaptureError.invalidTransition) { try recorder.stop() }
        try recorder.start(source: source, profile: f.profile)
        #expect(recorder.state == .capturing)
        #expect(throws: CaptureError.invalidTransition) { try recorder.start(source: source, profile: f.profile) }
        try recorder.pause()
        #expect(recorder.state == .paused)
        #expect(!source.isRunning)
        try recorder.resume()
        #expect(recorder.state == .capturing)
        try recorder.stop()
        #expect(recorder.state == .ready)
    }

    @Test func pauseDropsNothingOfWhatWasCaptured() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource()
        let recorder = f.recorder()
        try recorder.start(source: source, profile: f.profile)
        source.emit(frames: 400)
        try recorder.pause()
        source.emit(frames: 999)
        try recorder.resume()
        source.emit(frames: 100)
        try recorder.stop()
        #expect(recorder.lastManifest?.totalFrames == 500)
    }

    @Test func deniedPermissionFailsWithoutCapturing() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource(authorization: .denied)
        let recorder = f.recorder()
        try recorder.start(source: source, profile: f.profile)
        #expect(recorder.state == .failed(.permissionDenied))
        #expect(!source.isRunning)
        #expect(!recorder.holdsResources)
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
    }

    @Test func fullDiskAtStartIsExplicit() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource()
        let recorder = f.recorder(probe: StorageProbe { _ in 10 })
        try recorder.start(source: source, profile: f.profile)
        #expect(recorder.state == .failed(.insufficientStorage))
        #expect(!source.isRunning && !recorder.holdsResources)
    }

    @Test func diskFillingMidCaptureKeepsWhatWasWritten() throws {
        let f = Fixture(); defer { f.cleanup() }
        let free = Counter()
        let source = SyntheticSource()
        let recorder = f.recorder(probe: StorageProbe { _ in free.next() })
        try recorder.start(source: source, profile: f.profile)   // probe 1: plenty
        source.emit(seconds: 1.5)                                // segment 1 opens (probe 2: plenty)
        free.exhaust()
        source.emit(seconds: 1)                                  // segment 2 fills, segment 3 refused
        #expect(recorder.state == .failed(.insufficientStorage))
        #expect(!source.isRunning && !recorder.holdsResources)
        let dir = try #require(recorder.lastDirectory)
        let manifest = try CaptureManifest.load(directory: dir)
        #expect(!manifest.completed && manifest.endReason == .failed)
        #expect(manifest.totalFrames == 2000)
        #expect(CaptureManifest.verify(directory: dir))
    }

    @Test func vanishedSourceIsAnExplicitError() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource()
        let recorder = f.recorder()
        try recorder.start(source: source, profile: f.profile)
        source.emit(frames: 300)
        source.disappear()
        #expect(recorder.state == .failed(.sourceLost))
        #expect(!source.isRunning && !recorder.holdsResources)
        let manifest = try #require(recorder.lastManifest)
        #expect(manifest.totalFrames == 300 && !manifest.completed)
    }

    @Test func nothingActiveAtRestAndAfterStop() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource()
        let recorder = f.recorder()
        #expect(!recorder.holdsResources && !source.isRunning)
        try recorder.start(source: source, profile: f.profile)
        #expect(recorder.holdsResources && source.isRunning)
        source.emit(frames: 10)
        try recorder.stop()
        #expect(!recorder.holdsResources && !source.isRunning)
        source.emit(frames: 10)   // a stopped source delivers nothing
        #expect(recorder.lastManifest?.totalFrames == 10)
    }

    @Test func limitReachedEndsTheCapture() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource()
        let recorder = f.recorder(maxSegments: 2)
        try recorder.start(source: source, profile: f.profile)
        source.emit(seconds: 5)
        #expect(recorder.state == .ready)
        #expect(!source.isRunning && !recorder.holdsResources)
        let manifest = try #require(recorder.lastManifest)
        #expect(manifest.endReason == .limitReached && manifest.segments.count == 2)
        #expect(manifest.completed)
    }

    @Test func permissionsAndVerifiableManifest() throws {
        let f = Fixture(); defer { f.cleanup() }
        let source = SyntheticSource()
        let recorder = f.recorder()
        try recorder.start(source: source, profile: f.profile)
        source.emit(seconds: 1.2)
        try recorder.stop()
        let dir = try #require(recorder.lastDirectory)
        #expect(f.mode(dir) == 0o700)
        #expect(f.mode(dir.deletingLastPathComponent()) == 0o700)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.sorted() == ["capture.json", "segment-0001.pcm", "segment-0002.pcm"])
        for name in files { #expect(f.mode(dir.appendingPathComponent(name)) == 0o600) }
        #expect(dir.deletingLastPathComponent().lastPathComponent == "profile-1")
        #expect(CaptureManifest.verify(directory: dir))
        let segment = dir.appendingPathComponent("segment-0001.pcm")
        var data = try Data(contentsOf: segment)
        data[0] ^= 0xFF
        try data.write(to: segment)
        #expect(!CaptureManifest.verify(directory: dir))
    }

    @Test func invalidProfilesAreRejected() {
        for id in ["../x", "a/b", "", "a b", String(repeating: "a", count: 65), ".."] {
            #expect(throws: CaptureError.invalidProfile) { try CaptureProfile(id: id) }
        }
        #expect((try? CaptureProfile(id: "Ab-9_z")) != nil)
    }

    /// Real browser profiles have spaces ("Profile 1"): each maps to its own
    /// stable, safe identity; an empty one (no profile) is refused.
    @Test func browserProfilesMapToSafeStableIdentities() throws {
        let names = ["Default", "Profile 1", "Profile_1", "Profile 12", "Guest Profile"]
        let ids = try names.map { try CaptureProfile(browserProfile: $0).id }
        #expect(Set(ids).count == names.count)
        #expect(try ids == names.map { try CaptureProfile(browserProfile: $0).id })
        #expect(ids.allSatisfy { (try? CaptureProfile(id: $0)) != nil })
        #expect(throws: CaptureError.invalidProfile) { try CaptureProfile(browserProfile: "") }
    }
}

/// Free-space script: plenty until `exhaust()`.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var exhausted = false
    func exhaust() { lock.withLock { exhausted = true } }
    func next() -> Int64 { lock.withLock { exhausted ? 0 : .max } }
}
