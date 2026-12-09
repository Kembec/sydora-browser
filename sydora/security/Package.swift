// swift-tools-version: 6.0
import PackageDescription

// Sydora's security policy: the decisions behind launch hardening (which
// launches may use the production keychain key, which command-line switches
// reach Chromium, when the DevTools port may open) and the agent security
// gateway (which tool calls an agent may make, on which targets, and what
// the local audit log records). Plain Swift, Foundation and CryptoKit, no
// AppKit and no engine: it builds and tests on its own
// (`swift test --package-path sydora/security`); the app applies its
// decisions (main.swift, SafeStorage.swift, AIControl.swift,
// BrowserTools.swift). The standard it enforces: sydora/security/STANDARD.md.
let package = Package(
    name: "SydoraSecurity",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SydoraSecurity", targets: ["SydoraSecurity"]),
    ],
    targets: [
        .target(name: "SydoraSecurity"),
        .testTarget(name: "SydoraSecurityTests", dependencies: ["SydoraSecurity"]),
    ]
)
