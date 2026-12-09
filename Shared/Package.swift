// swift-tools-version: 6.0
import PackageDescription

// What Sydora for Mac and Sydora for iPhone and iPad have in common:
// sharing bookmarks as encrypted links (see docs/sharing.md).
let package = Package(
    name: "SydoraShared",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "SydoraShared", targets: ["SydoraShared"]),
    ],
    targets: [
        .target(name: "SydoraShared"),
        .testTarget(name: "SydoraSharedTests", dependencies: ["SydoraShared"]),
    ]
)
