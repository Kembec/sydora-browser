// swift-tools-version: 6.0
import PackageDescription

// The C interface of Sydora's Rust core (include/sydora_core.h) as a Swift
// module. The library itself is Cargo's (`cargo build --release`), which
// App/build.sh runs before Swift; App/Package.swift says where it lies.
// See sydora/docs/RUST.md.
let package = Package(
    name: "SydoraRustCore",
    products: [.library(name: "SydoraRustCore", targets: ["SydoraRustCore"])],
    targets: [.systemLibrary(name: "SydoraRustCore", path: "include")]
)
