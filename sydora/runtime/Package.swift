// swift-tools-version: 6.0
import PackageDescription

// Sydora's resource runtime: the deterministic policy behind the resource
// governor (page residency, memory budget, work-protection leases, the
// background-load queue, byte-bounded caches, latency statistics). Plain
// Swift and Foundation, no AppKit and no engine: it builds and tests on its
// own (`swift test --package-path sydora/runtime`), and the app applies its
// decisions (App/Sources/OpenArch/Browser/ResourceGovernor.swift).
// See sydora/docs/RESOURCE-GOVERNOR.md.
let package = Package(
    name: "SydoraRuntime",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SydoraRuntime", targets: ["SydoraRuntime"]),
    ],
    targets: [
        .target(name: "SydoraRuntime"),
        .testTarget(name: "SydoraRuntimeTests", dependencies: ["SydoraRuntime"]),
    ]
)
