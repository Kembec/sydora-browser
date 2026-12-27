# Known issues and limitations

Updated 2026-12-26. Each entry says what was observed and how to lift it.

## Security: the engine lags Chrome stable

- Sydora runs **Chrome 159.0.8154.113** (`sydora/engine.lock`) and misses no
  known security fix (`chromium_security.py status`, 2026-12-26). It is one
  major version behind: Chrome 160 is only in an early rollout (0.5 %), and
  its 7-day target starts when it is promoted.
- Lifted by building Sydora's own 160 engine under the
  [Chromium update protocol](ENGINE.md). `sydora-security-watch.yml` opens
  an "Engine security skew" issue when a fix is missing past its target.

## Swift 6.2 is not supported

- `App/build.sh` refuses a toolchain older than Swift 6.3 (`sydora/brand.env`).
  Swift 6.2.3 (Xcode 26.2) miscompiled the release build: a `Trace/BPT trap`
  right after the first inline-completion check (on 2026-12-08 the
  backtrace put it in Chromium's allocator, reached from
  `CommandBarModel.rebuild()` growing a string). Until 2026-12-13 the build fell back to the debug
  configuration on 6.2.x; that fallback is gone.
- Evidence, 2026-12-13 (GitHub macos-latest, engine 158.0.8127.91, release
  configuration, two runs per cell):

  | Source | Swift 6.2.3 (Xcode 26.2) | Swift 6.3.3 (Xcode 26.6) |
  |---|---|---|
  | a795188 (where the crash was first seen) | 2/2 trap, 119 checks, no `DONE` | 2/2 no crash, 5/5 inline-completion checks, `DONE`, 341–342 checks |
  | 9a3bb53 | does not type-check (`SelfTestInteraction.swift:754`, sending risks data races) | 2/2 no crash, 5/5 inline-completion checks, `DONE`, 349–352 checks |

  The runs that reach `DONE` still fail 9–14 checks that depend on the
  runner (window focus, Boost, tab audio, frame colour; see Self-test
  below), none in the command bar. Same source and engine, only
  Xcode (compiler and SDK) differs, so a corruption in Sydora's own code
  that any toolchain would expose is ruled out. Not
  reduced to a standalone compiler test case. The matrix lives in the
  `diag/kem960-swift-matrix` branch (workflow `sydora-selftest-full.yml`,
  input `source` = the revision to test).

### Building with the Command Line Tools instead of Xcode

Seen on 2026-12-24 with the Command Line Tools 26.6 (Swift 6.3.3) installed
over an older version: `swift build` rejects `Package.swift` (`.v15` and
`swiftLanguageMode` unknown), because old `*.private.swiftinterface` files are
left in `usr/lib/swift/pm`. Reinstalling the tools should remove them (not tried); a
copy of that folder without them, named in `SWIFTPM_CUSTOM_LIBS_DIR`, builds.
The FoundationModels macros come only with Xcode.

## Identity leftovers that need an engine rebuild

- Chromium's helper apps are still named "Chromium Helper" with bundle ids
  `org.chromium.Chromium.helper*`, shared with other Chromium builds
  (Activity Monitor, some macOS prompts). Data and keychain are separate regardless.

## Signing and distribution

- Public builds are ad hoc: they run on the Mac that built them. Another
  Mac needs a Developer ID signature and notarization (`SIGN_IDENTITY`,
  `TEAM_ID` in your `identity.local.env`). An Apple Development certificate
  expires yearly: rebuild before it does.
- The keychain item "<NAME> Safe Storage" is bound to the signing identity;
  a build signed differently asks for keychain access again, or (ad hoc)
  uses Chromium's mock key, so its cookies would not be readable.

## Kept external services

- `shtrl.ink`: Kembec's link shortener, Sydora's link-sharing relay,
  contacted only when you share a link from the app. It must run the
  `relay/` protocol; until it does, live shares fail (set your own relay
  in Settings meanwhile).
- Chromium's component updater (Safe Browsing, CRLSets, Widevine) talks to
  Google, as in Chrome.
- Turned off: remote feature switches (`sydora.kembec.com/feature-switches.json`)
  and Sydora's in-app updater. No telemetry exists.

## Migration from Arc

- Easels and Notes are stored on Arc's servers; they cannot be imported
  from the Mac. Export them from Arc while it still works.
- Arc's "URL contains …" link rules are not mapped (only the default).
- Favicons of non-default profiles are not imported; they load again on visit.
- Arc profiles from another Mac (no space here) are skipped on purpose.
- A backup taken while Arc runs may show a SQLite freelist warning for
  `Web Data`; a cold backup with Arc quit avoids it.

## After the 2026-12 rename

One-time effects of moving every inherited name to Sydora's:

- The bundle id changed: preferences move over on the first launch
  (`LEGACY_BUNDLE_IDS`), but macOS asks again for permissions tied to the
  bundle id (camera, microphone, screen recording, notifications) and for
  the default browser, and may ask once for the "<NAME> Safe Storage"
  keychain item.
- The "links in Little Sydora" setting and the saved window position return
  to their defaults (their keys were renamed).
- A Chrome or Firefox profile imported before the rename is not recognized
  when imported again: it comes in once more as a new profile and space.
  Delete the older copy if that happens.
- The first `update.sh install-local` over a build from before the rename
  refuses (the installed app has no `SydoraChannel`); set
  `SYDORA_REPLACE_CHANNEL=1` for that one install.
- Live shares made with the old relay and its link format do not open.

## Self-test

- `--selftest` has checks that need an idle Mac (focus and keyboard: Peek,
  Boost, ⌘W, collapsed-sidebar float, …); they fail on a busy Mac and on
  unmodified upstream too. `--import-test` must pass with 0 failures: CI
  and `release.sh` gate on it.
- Those failures come from the runner, not from the engine. Evidence, 2026-12-24 to 26
  (GitHub macos-latest, same suites, workflow `sydora-selftest-full.yml`):
  engine 158.0.8127.91 reported 14 failures (run 51661390694), 159.0.8154.59
  reported 14 and 15 (51659674274, 51661298422) and 159.0.8154.113 reported 14
  and 14 (51869793752, 51869804578). No check fails on 159.0.8154.113 that did
  not already fail on 159.0.8154.59.
- `--popup-test` opens no extension popup on the GitHub runner with either
  engine; the full self-test's own popup checks pass there with both.
- The memory benchmark (`scripts/memory-bench.sh`) runs through the
  self-test, which turns off Chrome's background throttling: it over-states
  memory and CPU compared with everyday use.
