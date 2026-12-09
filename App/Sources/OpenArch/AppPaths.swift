import Foundation
import SydoraSecurity

enum AppPaths {
    /// Set once at startup, before anything reads a path.
    nonisolated(unsafe) static var isSelfTest = false

    /// Sydora: the everyday data folder (production), a folder of its own
    /// (OPENARCH_DATA_DIR: development) or the self-test's. Decides the
    /// keychain item, the command line Chromium sees and the DevTools port
    /// (SydoraSecurity.LaunchPolicy). Read only after isSelfTest is set.
    static let launchKind: LaunchKind = LaunchPolicy.kind(.init(
        isSelfTest: isSelfTest,
        customDataDirectory: ProcessInfo.processInfo.environment["OPENARCH_DATA_DIR"],
        defaultDataDirectory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Brand.name, isDirectory: true).path))

    /// Whether showing a tab activates OpenArch, as in everyday use. The
    /// self-test keeps it in the background, except the memory bench, which
    /// has to show and hide tabs the way everyday use does.
    static var panesActivate: Bool {
        !isSelfTest || CommandLine.arguments.contains("--memory-bench")
    }

    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // OPENARCH_DATA_DIR: a data folder of its own, so a test build runs
        // next to the OpenArch in use without touching its data.
        if !isSelfTest, let custom = ProcessInfo.processInfo.environment["OPENARCH_DATA_DIR"], !custom.isEmpty {
            let url = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        var url = base.appendingPathComponent(isSelfTest ? Brand.name + " SelfTest" : Brand.name, isDirectory: true)
        // SYDORA_SELFTEST_DATA: a self-test folder of its own (the privacy
        // gate), so another session's self-test on the shared folder can't
        // mix its library into the run. Never the everyday folder.
        if isSelfTest, let custom = ProcessInfo.processInfo.environment["SYDORA_SELFTEST_DATA"], !custom.isEmpty {
            let folder = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            if let safe = selfTestFolder(folder, outside: base) {
                url = safe
            } else {
                log("SYDORA_SELFTEST_DATA refused (inside or above Application Support, or a folder that is not a self-test's): using \(url.path)")
            }
        }
        // A fresh folder per test run; --keep-data starts a second instance on
        // the running test's data (the second-launch test).
        if isSelfTest && !CommandLine.arguments.contains("--keep-data") {
            try? FileManager.default.removeItem(at: url)
        }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if isSelfTest { FileManager.default.createFile(atPath: url.appendingPathComponent(selfTestMarker).path, contents: nil) }
        return url
    }()

    /// Marks a folder a self-test made, so a self-test only ever deletes its own.
    private static let selfTestMarker = ".sydora-selftest"

    /// A self-test data folder from SYDORA_SELFTEST_DATA, or nil when it could
    /// be someone's data: anything inside or above Application Support (the
    /// everyday folder, other apps' data, the home folder), after resolving
    /// symbolic links and ignoring case (APFS), or an existing folder with
    /// content that no self-test made.
    static func selfTestFolder(_ folder: URL, outside support: URL) -> URL? {
        let files = FileManager.default
        func resolved(_ url: URL) -> [String] {
            var existing = url.standardizedFileURL
            var rest: [String] = []
            while !files.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
                rest.insert(existing.lastPathComponent, at: 0)
                existing.deleteLastPathComponent()
            }
            let real = existing.resolvingSymlinksInPath()
            return (real.pathComponents + rest).filter { $0 != "/" }.map { $0.lowercased() }
        }
        let candidate = resolved(folder)
        let protected = resolved(support)
        guard !candidate.isEmpty else { return nil }
        let inside = candidate.starts(with: protected)
        let above = protected.starts(with: candidate)
        if inside || above { return nil }
        if let content = try? files.contentsOfDirectory(atPath: folder.path), !content.isEmpty,
           !content.contains(selfTestMarker) {
            return nil
        }
        return folder
    }

    /// Chromium's user data directory; profiles live directly below it.
    static var chromiumData: URL {
        let url = support.appendingPathComponent("Chromium", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A directory for a new profile: "Profile N" that none of |used| has
    /// and Chromium keeps no data under, so a new profile never starts out
    /// with the logins of one that was there before.
    static func unusedProfileDirectory(besides used: Set<String>) -> String {
        var index = 2
        while used.contains("Profile \(index)")
            || FileManager.default.fileExists(atPath: chromiumData.appendingPathComponent("Profile \(index)").path) {
            index += 1
        }
        return "Profile \(index)"
    }

    /// Unpacked extensions in a Resources subfolder: "BuiltinExtensions" are
    /// part of OpenArch, "Extensions" only serve the self-test. Chromium
    /// writes into an unpacked extension's folder (_metadata for its rules),
    /// which would break the app's signature, so they load from a copy in
    /// Application Support, made again whenever the app's copy changes.
    static func bundledExtensions(_ folder: String) -> [String] {
        let files = FileManager.default
        guard let source = Bundle.main.resourceURL?.appendingPathComponent(folder),
              let names = try? files.contentsOfDirectory(atPath: source.path).filter({ !$0.hasPrefix(".") })
        else { return [] }
        let target = support.appendingPathComponent(folder, isDirectory: true)
        let stampFile = target.appendingPathComponent(".source")
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let stamp = "\(build) \(newestModification(in: source))"
        if (try? String(contentsOf: stampFile, encoding: .utf8)) != stamp {
            do {
                try? files.removeItem(at: target)
                try files.copyItem(at: source, to: target)
                try stamp.write(to: stampFile, atomically: true, encoding: .utf8)
            } catch {
                log("could not copy \(folder): \(error)")
                return names.sorted().map { source.appendingPathComponent($0).path }
            }
        }
        return names.sorted().map { target.appendingPathComponent($0).path }
    }

    private static func newestModification(in folder: URL) -> Int {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        var newest = 0.0
        while let file = files?.nextObject() as? URL {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            newest = max(newest, date?.timeIntervalSince1970 ?? 0)
        }
        return Int(newest)
    }
}

func log(_ message: String) {
    print("[OpenArch] \(message)")
}

@MainActor
func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated(work) }
}
