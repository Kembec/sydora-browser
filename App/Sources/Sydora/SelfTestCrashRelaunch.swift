import AppKit
import SydoraCore

/// Sydora (S-02): a renderer crash, then a relaunch. `--selftest
/// --release-test` first runs two launches of its own on one data folder,
/// each its own process (Chromium starts once per process):
///   1. a tab's renderer crashes while a witness tab runs; the app keeps
///      running and then quits on its own;
///   2. on the data launch 1 left (--keep-data): both tabs come back with
///      their identity and address, the crashed one loads, and its renderer
///      crashing again still leaves the app and the witness running.
/// The parent checks that each launch ended by itself (exit 0, no signal),
/// so a crash that takes the app down fails the run even without a log.
enum CrashRelaunchSelfTest {
    static let affectedURL = "https://example.org/crash-relaunch"
    static let witnessURL = "https://example.com/crash-relaunch-witness"
    /// Seconds a launch may take before it counts as hung.
    static let launchTimeout: TimeInterval = 180

    /// The launch this process is (--crash-relaunch-phase N), or 0.
    static let phase: Int = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--crash-relaunch-phase"), index + 1 < arguments.count else { return 0 }
        return Int(arguments[index + 1]) ?? 0
    }()

    /// The parent's verdict, for this launch's own release checks: nil when
    /// the launches did not run here.
    nonisolated(unsafe) static var passed: Bool?
    /// Failures this launch found (SelfTest's own list is private to it).
    nonisolated(unsafe) static var failed = 0
    /// Renderers the engine reported as ended since the count started, so a
    /// check after chrome://crash or chrome://kill knows one really ended.
    nonisolated(unsafe) static var rendererEnds = 0

    /// Counts every renderer that ends, on top of the handler already set.
    @MainActor static func countRendererEnds() {
        let previous = OACPane.renderProcessGoneHandler
        OACPane.renderProcessGoneHandler = { status, code in
            rendererEnds += 1
            previous?(status, code)
        }
    }
    nonisolated(unsafe) private static var parentFailures: [String] = []

    private static func expect(_ condition: Bool, _ message: String) {
        Swift.print("[selftest] \(condition ? "ok  " : "FAIL") \(message)")
        if !condition { parentFailures.append(message) }
    }

    /// The two launches, from a parent that never starts Chromium.
    static func runPhases() {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("sydora-crash-relaunch-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: folder) }
        for phase in 1...2 {
            Swift.print("[selftest] STEP crash relaunch launch \(phase)")
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            process.arguments = ["--selftest", "--release-test", "--crash-relaunch-phase", "\(phase)"] + (phase > 1 ? ["--keep-data"] : [])
            var environment = ProcessInfo.processInfo.environment
            environment["SYDORA_SELFTEST_DATA"] = folder.path
            process.environment = environment
            do { try process.run() } catch {
                expect(false, "crash relaunch: launch \(phase) starts (\(error))")
                break
            }
            let deadline = Date().addingTimeInterval(launchTimeout)
            while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
            let hung = process.isRunning
            if hung { process.terminate(); process.waitUntilExit() }
            let reason = process.terminationReason == .exit ? "exit" : "signal"
            expect(!hung && process.terminationReason == .exit && process.terminationStatus == 0,
                   "crash relaunch: launch \(phase) ends on its own, not by a signal (\(hung ? "hung" : reason) \(process.terminationStatus))")
            let reported = (try? String(contentsOf: folder.appendingPathComponent(resultName(phase)), encoding: .utf8)).flatMap { Int($0) }
            expect(reported == 0, "crash relaunch: launch \(phase) passes its checks (\(reported.map { "\($0) failures" } ?? "no result"))")
            if reported != 0 { break }
        }
        passed = parentFailures.isEmpty
        Swift.print("[selftest] RELAUNCH DONE failures=\(parentFailures.count) \(parentFailures)")
    }

    private static func resultName(_ phase: Int) -> String { "crash-relaunch-\(phase)" }

    /// Written in the launch's own data folder, which the parent chose.
    static func report() {
        try? "\(failed)".write(to: AppPaths.support.appendingPathComponent(resultName(phase)), atomically: true, encoding: .utf8)
    }

    /// Launch 1 leaves the tabs' ids here for launch 2.
    static var idsFile: URL { AppPaths.support.appendingPathComponent("crash-relaunch-ids") }
}

extension SelfTest {
    /// One launch of the crash relaunch check; reports before |done|.
    func crashRelaunchPhase(then done: @escaping () -> Void) {
        let finish = {
            CrashRelaunchSelfTest.report()
            done()
        }
        CrashRelaunchSelfTest.countRendererEnds()
        if CrashRelaunchSelfTest.phase == 1 { crashBeforeRelaunch(then: finish) } else { recoverAfterRelaunch(then: finish) }
    }

    private func check(_ condition: Bool, _ message: String) {
        expect(condition, message)
        if !condition { CrashRelaunchSelfTest.failed += 1 }
    }

    private func crashBeforeRelaunch(then done: @escaping () -> Void) {
        let witness = browser.openInNewTab(CrashRelaunchSelfTest.witnessURL)
        let tab = browser.openInNewTab(CrashRelaunchSelfTest.affectedURL)
        eventually({ tab.pane?.isLoaded == true && !tab.isLoading && witness.pane?.isLoaded == true }, timeout: 15) { loaded in
            self.check(loaded, "launch 1 loads the tab whose renderer will crash and the witness")
            witness.pane?.executeJavaScript("window.__sydoraWitness = 7")
            let ended = CrashRelaunchSelfTest.rendererEnds
            tab.pane?.loadURL("chrome://crash")
            after(4) {
                self.check(CrashRelaunchSelfTest.rendererEnds > ended, "launch 1: the tab's renderer really ends")
                self.check(self.browser.allTabs.contains { $0 === tab } && self.browser.allTabs.contains { $0 === witness },
                           "launch 1: a renderer crash removes no tab from the sidebar")
                self.evaluate("window.__sydoraWitness", in: witness) { value in
                    self.check(value as? Int == 7, "launch 1: the witness keeps its page state after the crash (\(String(describing: value)))")
                    let ids = [tab.id.uuidString, witness.id.uuidString].joined(separator: "\n")
                    try? ids.write(to: CrashRelaunchSelfTest.idsFile, atomically: true, encoding: .utf8)
                    self.library.save()
                    done()
                }
            }
        }
    }

    private func recoverAfterRelaunch(then done: @escaping () -> Void) {
        let ids = ((try? String(contentsOf: CrashRelaunchSelfTest.idsFile, encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { UUID(uuidString: String($0)) }
        let tab = ids.first.flatMap { id in browser.allTabs.first { $0.id == id } }
        let witness = ids.dropFirst().first.flatMap { id in browser.allTabs.first { $0.id == id } }
        guard let tab, let witness else {
            check(false, "launch 2 finds the crashed tab and the witness by their ids (\(ids.count) ids saved)")
            return done()
        }
        check(tab.currentURL == CrashRelaunchSelfTest.affectedURL && witness.currentURL == CrashRelaunchSelfTest.witnessURL,
              "launch 2: both tabs come back with their identity and address (\(tab.currentURL), \(witness.currentURL))")
        browser.select(witness)
        eventually({ witness.pane?.isLoaded == true && !witness.isLoading }, timeout: 15) { _ in
            witness.pane?.executeJavaScript("window.__sydoraWitness = 7")
            self.browser.select(tab)
            self.eventually({ tab.pane?.isLoaded == true && !tab.isLoading }, timeout: 15) { _ in
                self.evaluate("location.href", in: tab) { href in
                    self.check(href as? String == CrashRelaunchSelfTest.affectedURL,
                               "launch 2: the tab that crashed before the relaunch loads its page (\(String(describing: href)))")
                    self.crashAgainAfterRelaunch(tab, witness: witness, then: done)
                }
            }
        }
    }

    private func crashAgainAfterRelaunch(_ tab: Item, witness: Item, then done: @escaping () -> Void) {
        let ended = CrashRelaunchSelfTest.rendererEnds
        tab.pane?.loadURL("chrome://crash")
        after(4) {
            self.check(CrashRelaunchSelfTest.rendererEnds > ended, "launch 2: the tab's renderer really ends again")
            self.check(self.browser.allTabs.contains { $0 === tab } && self.browser.allTabs.contains { $0 === witness },
                       "launch 2: the renderer crashing again removes no tab from the sidebar")
            self.evaluate("window.__sydoraWitness", in: witness) { value in
                self.check(value as? Int == 7, "launch 2: the witness keeps its page state after the second crash (\(String(describing: value)))")
                tab.pane?.loadURL("data:text/html,<title>recovered-after-relaunch</title>")
                after(3) {
                    self.evaluate("document.title", in: tab) { title in
                        self.check(title as? String == "recovered-after-relaunch",
                                   "launch 2: the tab loads a page again after the second crash (\(String(describing: title)))")
                        done()
                    }
                }
            }
        }
    }
}
