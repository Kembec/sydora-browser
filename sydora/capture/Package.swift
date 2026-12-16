// swift-tools-version: 6.0
import PackageDescription

// Sydora's audio capture control (KEM-898): the capture lifecycle, an explicit
// audio source, and a bounded segment recorder. No ASR, no UI and no engine:
// it builds and tests on its own (`swift test --package-path sydora/capture`)
// with the synthetic source, same shape as sydora/runtime.
let package = Package(
    name: "SydoraCapture",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SydoraCapture", targets: ["SydoraCapture"]),
    ],
    targets: [
        .target(name: "SydoraCapture"),
        .testTarget(name: "SydoraCaptureTests", dependencies: ["SydoraCapture"]),
    ]
)
