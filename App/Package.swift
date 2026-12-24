// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Sydora runs on Chrome's own framework with Sydora's layer
// (docs/chromium-engine.md). The bridge's classes (OACEngine, OACPane,
// OACProfile) live in the framework; SYDORA_ENGINE_FRAMEWORKS, set by
// App/build.sh, is the folder that holds it. Without it, the engine
// scripts/fetch-chromium-engine.sh put into Vendor/engine.
let engineFrameworks = ProcessInfo.processInfo.environment["SYDORA_ENGINE_FRAMEWORKS"]
    ?? URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("../Vendor/engine/Chromium.app/Contents/Frameworks")
        .standardizedFileURL.path

// The Sydora Privacy Engine (sydora/privacy-ffi, Rust): App/build.sh builds
// the static library and sets SYDORA_PRIVACY_LIB to its folder.
let privacyLib = ProcessInfo.processInfo.environment["SYDORA_PRIVACY_LIB"]
    ?? URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent(".build/privacy-engine/release")
        .standardizedFileURL.path

let package = Package(
    name: "Sydora",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../Shared"),
        .package(path: "../Localization"),
        // Sydora: launch hardening and the agent security gateway's policy
        // (sydora/security, tested on its own).
        .package(path: "../sydora/security"),
        // Sydora: integration lifecycle and shared requests (sydora/integrations).
        .package(path: "../sydora/integrations"),
        // Sydora: the resource governor's policy (sydora/runtime).
        .package(path: "../sydora/runtime"),
        // Sydora: the audio capture lifecycle (sydora/capture, tested on its own).
        .package(path: "../sydora/capture"),
    ],
    targets: [
        .target(
            name: "SydoraCore",
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags(["-F", engineFrameworks, "-framework", "Chromium Framework"]),
                .linkedFramework("AppKit"),
            ]
        ),
        // Sydora's built-in content blocker: the request filter the engine
        // asks about every request (PrivacyShield.swift).
        .target(
            name: "SydoraPrivacy",
            dependencies: ["SydoraCore"],
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags(["-L", privacyLib, "-lsydora_privacy_ffi"]),
                // What Rust's standard library needs beyond libSystem
                // (cargo rustc -- --print native-static-libs).
                .linkedLibrary("iconv"),
            ]
        ),
        // Netflix and Disney+ in a Chromium page: Apple's sample-buffer
        // player with FairPlay keys, and a copy of the site's controls over
        // it (ProtectedVideo.swift). Objective-C++, adapted from Ardia.
        .target(
            name: "SydoraProtectedVideo",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("WebKit"),
            ]
        ),
        .executableTarget(
            name: "Sydora",
            dependencies: ["SydoraCore", "SydoraProtectedVideo", "SydoraPrivacy",
                           .product(name: "SydoraLocalization", package: "Localization"),
                           .product(name: "SydoraShared", package: "Shared"),
                           .product(name: "SydoraSecurity", package: "security"),
                           .product(name: "SydoraIntegrations", package: "integrations"),
                           .product(name: "SydoraRuntime", package: "runtime"),
                           .product(name: "SydoraCapture", package: "capture")],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                // Apple's on-device model (macOS 26 and later); Sydora still starts on macOS 15.
                .unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "FoundationModels"]),
            ]
        ),
        // The player behind Spotify in Chromium (FairPlay.swift), a
        // process of its own: App/build.sh puts it into
        // Contents/Helpers/SydoraFairPlay.app. Swift 5 mode, to stay
        // close to the code it is adapted from (Ardia's).
        .executableTarget(
            name: "SydoraFairPlay",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ],
    cxxLanguageStandard: .cxx20
)
