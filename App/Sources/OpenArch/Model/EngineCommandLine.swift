import Darwin
import Foundation
import SydoraSecurity

// <crt_externs.h>: the process's argc and argv, as the engine reads them.
// Not imported into Swift's Darwin module; plain C functions.
@_silgen_name("_NSGetArgv") private func processArgv() -> UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>
@_silgen_name("_NSGetArgc") private func processArgc() -> UnsafeMutablePointer<Int32>

/// Sydora: the command line Chromium sees. The engine reads the process's
/// own argv (`_NSGetArgv`) when it starts and passes all of it to Chrome, so
/// whoever starts the app could add any Chrome switch: a DevTools port that
/// hands out every cookie decrypted, extensions, `--remote-allow-origins`.
/// A production launch (the everyday data folder) keeps only the executable;
/// development and self-test launches keep everything
/// (SydoraSecurity.LaunchPolicy.engineArguments). Sydora's own switches
/// (extensions, keychain, the DevTools port of a sealed AI-control grant)
/// come from OACEngineSettings, not from argv.
enum EngineCommandLine {
    /// Rewrites the process's argv before OACEngine.start reads it. Swift's
    /// CommandLine.arguments keeps the original (already read).
    static func restrict(_ arguments: [String]) {
        let (kept, dropped) = LaunchPolicy.engineArguments(arguments, kind: AppPaths.launchKind)
        guard !dropped.isEmpty else { return }
        // Lives as long as the process: Chromium keeps pointers into argv.
        let vector = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: kept.count + 1)
        for (index, argument) in kept.enumerated() { vector[index] = strdup(argument) }
        vector[kept.count] = nil
        processArgv().pointee = vector
        processArgc().pointee = Int32(kept.count)
        // Names only, never values (a value may be a path or a token).
        let names = dropped.filter { $0.hasPrefix("-") }.map { String($0.split(separator: "=").first ?? "").prefix(40) }
        log("Launch: everyday data folder, \(dropped.count) command-line argument(s) not passed to Chromium: \(names.joined(separator: " "))")
    }

    /// What argv holds now (for the self-test).
    static var current: [String] {
        let count = Int(processArgc().pointee)
        guard let vector = processArgv().pointee else { return [] }
        return (0..<count).compactMap { vector[$0].map { String(cString: $0) } }
    }
}
