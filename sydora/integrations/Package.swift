// swift-tools-version: 6.0
import PackageDescription

// Sydora's integration core: how internal tools (Live Folders today, the
// Git client later) start, stop, share requests and stay within budget.
// Foundation only, no AppKit, no Chromium: unit-tested with `swift test`.
// See sydora/docs/PERFORMANCE-CONSTITUTION.md.
let package = Package(
    name: "integrations",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SydoraIntegrations", targets: ["SydoraIntegrations"]),
    ],
    targets: [
        .target(name: "SydoraIntegrations"),
        // Synthetic before/after model of Live Folders' network work.
        .executableTarget(name: "LiveFoldersBench", dependencies: ["SydoraIntegrations"]),
        .testTarget(name: "SydoraIntegrationsTests", dependencies: ["SydoraIntegrations"]),
    ]
)
