// swift-tools-version: 6.0
import PackageDescription

// The language layer is its own package so its tests run without Chrome's
// framework (App's executable target links it).
let package = Package(
    name: "SydoraLocalization",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SydoraLocalization", targets: ["SydoraLocalization"]),
    ],
    targets: [
        .target(name: "SydoraLocalization"),
        .testTarget(name: "SydoraLocalizationTests", dependencies: ["SydoraLocalization"]),
    ]
)
