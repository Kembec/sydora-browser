// swift-tools-version: 6.0
import PackageDescription

// Sydora's transcript library: local transcripts kept per profile,
// encrypted at rest with a key the system keychain protects, written so an
// interrupted save never corrupts what was there, searched in memory, and
// exported only by explicit selection. Foundation, CryptoKit and Security,
// no AppKit, no engine and no network: it builds and tests on its own
// (`swift test --package-path sydora/transcripts`). Capture and speech
// recognition are not here; they hand finished results to `TranscriptLibrary`.
// See sydora/docs/TRANSCRIPT-LIBRARY.md.
let package = Package(
    name: "SydoraTranscripts",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SydoraTranscripts", targets: ["SydoraTranscripts"]),
    ],
    targets: [
        .target(name: "SydoraTranscripts"),
        .testTarget(name: "SydoraTranscriptsTests", dependencies: ["SydoraTranscripts"]),
    ]
)
