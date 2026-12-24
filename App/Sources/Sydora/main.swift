import AppKit
import SydoraCore
import SydoraLocalization
import SydoraSecurity

setvbuf(stdout, nil, _IOLBF, 0)

// Before AppKit or SwiftUI reads a localized string: apply the saved
// language choice to the bundle. A change in Settings takes effect on the
// next launch, which Settings explains.
Localization.bootstrap()

let arguments = CommandLine.arguments
AppPaths.isSelfTest = arguments.contains("--selftest")
// Sydora: the everyday data folder takes no settings from the command line
// (`-aiControlGrant …`, `-AppleLanguages …`): only what the app saved.
if AppPaths.launchKind == .production {
    UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
}
if !AppPaths.isSelfTest { LegacyDefaults.migrate() }

// scripts/make-icons.sh: the app icon and the website's, from AppIcons.
if let index = arguments.firstIndex(of: "--export-icons"), index + 1 < arguments.count {
    AppIcons.exportIcons(to: URL(fileURLWithPath: arguments[index + 1]))
    exit(0)
}

// --selftest --keychain-test: three launches on one data folder, from the
// mock keychain to the login keychain (SelfTestKeychain.swift).
if AppPaths.isSelfTest, arguments.contains("--keychain-test") {
    exit(KeychainSelfTest.runPhases())
}

// --selftest --release-test: first the two launches of the crash relaunch
// check (SelfTestCrashRelaunch.swift), then this launch's release checks.
if AppPaths.isSelfTest, arguments.contains("--release-test"), CrashRelaunchSelfTest.phase == 0 {
    CrashRelaunchSelfTest.runPhases()
}

guard OACEngine.loadFramework() else {
    fatalError("Could not load Chromium Framework")
}

// Must exist before Chrome starts (it subclasses Chrome's BrowserCrApplication).
let app = OACApplication.shared
let delegate = AppDelegate(selfTest: AppPaths.isSelfTest)
app.delegate = delegate

NativeMessaging.importHosts(into: AppPaths.chromiumData)

// Self-test: does a copy of Arc's profile (extensions, settings) load?
if AppPaths.isSelfTest, arguments.contains("--arc-profile-test") {
    try? ArcProfileImport.cloneProfile(into: AppPaths.chromiumData.appendingPathComponent("Default"))
}

// The key for passwords and cookies: "Sydora Safe Storage" in the login
// keychain for Developer ID builds, the mock keychain for ad-hoc builds
// (--login-keychain / --mock-keychain choose). Data still on the mock key
// moves to the keychain's here, before Chromium opens it.
var safeStorageArguments = arguments
switch KeychainSelfTest.phase {
case 1: safeStorageArguments.append("--mock-keychain")
case 2, 3: safeStorageArguments.append("--login-keychain")
default: break
}
SafeStorage.prepare(chromiumData: AppPaths.chromiumData, arguments: safeStorageArguments)

// A full import from Arc replaces the profile before Chromium opens it.
ArcProfileImport.runIfPending(chromiumData: AppPaths.chromiumData) {
    // <profile>/History: its pages are that profile's.
    History().importChromiumHistory(from: $0, profile: $0.deletingLastPathComponent().lastPathComponent)
}
// Sydora: the command bar's index was shared by every profile before; its
// pages go to the profiles whose own history has them, while Chromium has
// not opened those databases yet (History.attributeLegacyVisits).
History().attributeLegacyVisits(chromiumData: AppPaths.chromiumData)
// Logins and passwords from other browsers or a CSV file, the same way.
if !AppPaths.isSelfTest {
    CredentialImport.runIfPending(chromiumData: AppPaths.chromiumData)
}

// An imported backup (Settings › Info › Sicherung) replaces the library
// before anything reads it.
if !AppPaths.isSelfTest {
    Backups.restorePendingIfAny()
}

let settings = OACEngineSettings()
settings.rootCachePath = AppPaths.chromiumData.path
settings.useMockKeychain = !SafeStorage.usesLoginKeychain
settings.keychainServiceName = SafeStorage.service
settings.keychainAccountName = SafeStorage.account
settings.extensionPaths = AppPaths.bundledExtensions("BuiltinExtensions")
ProtectedContent.prepare(extensions: settings.extensionPaths)
// Netflix in Chromium needs requests that say they come from Safari: an
// extension of its own, loaded only while the setting is on (see
// ProtectedVideo.safariUserAgentLoaded).
if ProtectedVideo.wasOnAtLaunch() || (AppPaths.isSelfTest && arguments.contains("--fairplay-test")) {
    let optional = AppPaths.bundledExtensions("OptionalExtensions")
    settings.extensionPaths += optional
    ProtectedVideo.safariUserAgentLoaded = !optional.isEmpty
}
if AppPaths.isSelfTest {
    // The probe extension checks extension APIs. The self-test window sits
    // behind other windows, so Chromium must not treat it as hidden, and its
    // (muted) test audio must start without a click.
    // Sydora: the resource benchmark runs as in everyday use: no probe
    // extension, and Chromium's own background throttling stays on.
    let resourceBench = arguments.contains("--resource-bench")
    if !arguments.contains("--marketing") && !arguments.contains("--show") && !resourceBench {
        settings.extensionPaths += AppPaths.bundledExtensions("Extensions")
    }
    // --extension <dir>: more unpacked extensions; --pin-extension <id>: show
    // one in the toolbar (for the popup timing test).
    for (index, argument) in arguments.enumerated() where index + 1 < arguments.count {
        if argument == "--extension" { settings.extensionPaths.append(arguments[index + 1]) }
    }
    let pinned = arguments.enumerated().filter { $0.offset > 0 && arguments[$0.offset - 1] == "--pin-extension" }.map(\.element)
    if !pinned.isEmpty {
        let profile = AppPaths.chromiumData.appendingPathComponent("Default", isDirectory: true)
        try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let preferences: [String: Any] = ["extensions": ["pinned_extensions": pinned]]
        try? JSONSerialization.data(withJSONObject: preferences).write(to: profile.appendingPathComponent("Preferences"))
    }
    // As after a session in a space on another profile: Chrome would then
    // start its global context ("Default") on that profile (see OACEngine).
    let localState = AppPaths.chromiumData.appendingPathComponent("Local State")
    if !FileManager.default.fileExists(atPath: localState.path) {
        let state: [String: Any] = ["profile": ["last_used": "Profile 2"]]
        try? JSONSerialization.data(withJSONObject: state).write(to: localState)
    }
    settings.extraSwitches = [
        "disable-backgrounding-occluded-windows", "disable-renderer-backgrounding",
        "disable-background-timer-throttling", "autoplay-policy=no-user-gesture-required",
    ]
    // Sydora: the resource benchmark measures with Chromium's own
    // background throttling, as in everyday use.
    if resourceBench { settings.extraSwitches.removeAll() }
    // The call test: Chromium's fake camera and microphone, without asking
    // (nor macOS).
    if arguments.contains("--call-test") {
        settings.extraSwitches += ["use-fake-device-for-media-stream", "use-fake-ui-for-media-stream"]
    }
    // The privacy gate (sydora/dev/privacy-gate.sh): Chromium's net log of
    // the run. Default capture mode: no cookies, credentials or bodies.
    if let index = arguments.firstIndex(of: "--netlog"), index + 1 < arguments.count {
        settings.extraSwitches += ["log-net-log=" + arguments[index + 1], "net-log-capture-mode=Default"]
    }
    if let vmodule = arguments.firstIndex(of: "--chromium-vmodule").map({ arguments[$0 + 1] }) {
        settings.extraSwitches += ["enable-logging=stderr", "vmodule=" + vmodule]
    }
}
// Sydora decides what a first launch shows (the onboarding); Chrome's own
// first-run pages and its default browser question never appear.
settings.extraSwitches += ["no-first-run", "no-default-browser-check"]
// Keep session cookies (those without an expiry) across launches, as Arc
// does: Chrome deletes them at start unless the profile "continues where it
// left off". That decision reads this switch (GetSessionStartupPref).
// The same switch makes Chrome restore its last session into a profile's
// first window: ChromeSessionFiles clears that session before Chrome starts.
settings.extraSwitches += ["restore-last-session"]
// Chrome treats a user data folder of its own (Sydora's, always) as a sign
// of cookie theft: it calls the keychain key unavailable ("v10") and
// encrypts with one of its own ("v11"). Cookies, the protected preferences'
// hashes and everything else Sydora encrypted before could not be read
// any more: Chrome dropped the cookies and reset the extensions.
// Sydora: the protection it stands for is kept on Sydora's side
// (SydoraSecurity.LaunchPolicy; sydora/security/chromium-exceptions.json):
// the everyday key is used only on the everyday folder, which takes no
// switches from the command line and opens DevTools only for a sealed grant.
settings.extraSwitches += ["disable-features=KeychainKeyProviderUserDataDirProtection"]
// When an http:// address can't be reached over https, Chrome asks before
// loading it over http in a tab-modal dialog. That dialog hangs off Chrome's
// own window widget, which Sydora's page windows don't have, and Chrome
// crashed on the missing widget (TabDialogManager: CHECK(host)). Without the
// dialog, Chrome shows the same question as a full-page warning in the page,
// which works in Sydora's window.
settings.extraSwitches += ["disable-features=HttpsFirstDialogUi"]
// Privacy (sydora/docs/PRIVACY-CONSTITUTION.md, PRIV-CHR-1), measured with
// the privacy gate's net log (sydora/dev/privacy-gate.sh), before and after:
// - AimEnabled off: Chromium's omnibox "AI Mode" asked www.google.com
//   (/async/folae) at every profile start, with the profile's Google cookies.
//   Sydora has no Chromium omnibox; Google Search's own pages are untouched.
// - ListAccounts only when there are Google cookies: Chromium asked
//   accounts.google.com which accounts a profile holds at every profile start,
//   even a profile nobody signed in to Google with. A profile signed in on
//   Google's web pages still is asked (needs an engine change; constitution,
//   residual risks).
settings.extraSwitches += ["disable-features=AimEnabled"]
// - Translate Ranker off: Chromium 159 downloads its ranker model from
//   www.gstatic.com on a clean start (traffic annotation ranker_url_fetcher,
//   hash 95682324). The download stops only with both features off
//   (translate_ranker_impl.cc); translation itself still works.
settings.extraSwitches += ["disable-features=TranslateRankerQuery,TranslateRankerEnforcement"]
settings.extraSwitches += ["enable-features=SkipListAccountsWithoutGaiaCookies,AvoidAutoTriggerListAccountsOnStale"]
// Sydora: `--remote-debugging-port` from the command line only outside the
// everyday folder; there, only Settings › KI-Steuerung's sealed grant.
settings.remoteDebuggingPort = LaunchPolicy.remoteDebuggingPort(
    kind: AppPaths.launchKind, arguments: arguments,
    grantedPort: AppPaths.isSelfTest ? nil : AIControl.port)
// Sydora: no Chromium session to restore (ChromeSessionFiles), unless
// another Sydora already runs on this folder (it gets the launch below).
if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
    .allSatisfy({ $0.processIdentifier == ProcessInfo.processInfo.processIdentifier }) {
    let removed = ChromeSessionFiles.clear(in: AppPaths.chromiumData)
    if removed > 0 { print("[Sydora] cleared \(removed) Chromium session entries") }
}
EngineCommandLine.restrict(arguments)
guard OACEngine.start(with: settings) else {
    // Usually another Sydora (say, a second copy of the app) already uses
    // this profile folder; Chromium has handed it this launch. Bring it to
    // the front and leave quietly.
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if let running = others.first {
        if !AppPaths.isSelfTest { running.activate() }
        print("[Sydora] already running as \(running.processIdentifier), handed the launch over")
        exit(0)
    }
    let alert = NSAlert()
    alert.messageText = "Sydora konnte Chromium nicht starten."
    alert.informativeText = "Starte Sydora bitte noch einmal. Wenn es wieder passiert, hilft ein Neustart des Macs."
    alert.runModal()
    exit(1)
}
// Sydora's content blocker, in every window, private ones included.
PrivacyShield.start()
OACEngine.runMessageLoop()
OACEngine.shutdown()
