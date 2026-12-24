# Known issues and limitations

Updated 2026-12-13. Each entry says what was observed and how to lift it.

## Security: the engine lags Chrome stable

- Sydora runs **Chrome 158.0.8127.91** (`sydora/engine.lock`). Chrome
  stable for Mac is **159.0.8154.59**; per the Chrome Releases blog
  (`scripts/chrome-cves.py 158.0.8127.88 159.0.8154.59`) 159 fixes
  **229 CVEs: 21 Critical, 182 High**, 21 Medium, 5 Low.
- Lifted by building Sydora's own 159 engine: a major version with
  Critical fixes, so 48 hours (24 if one is exploited) under the
  [Chromium update protocol](ENGINE.md). `sydora-security-watch.yml` keeps
  the "Engine security skew" issue open until it is pinned.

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

## A renderer crash ends the whole app

- Reproduced with engine 158.0.8127.91 (`engine.lock`), on unmodified
  `main` and with `--release-test`: after `chrome://crash` in one tab,
  Chromium logs `sad_tab_controller.cc:32 Check failed: browser_view.` and
  the app ends with a segmentation fault. One page's renderer crash should
  only show that tab's crash page; every other tab and window keeps running.
- Likely cause: the sad tab looks for the tab's `BrowserView`
  (`FindContentsWebView`), a check that is not fatal before M162 and is then
  dereferenced. Sydora's panes live in hidden browsers with no
  `BrowserView`. Fixing it is an engine change (`engine/chromium/sydora/`,
  e.g. not creating Chrome's sad tab for Sydora's panes, which already
  report the crash through `renderProcessGoneHandler`), so it needs an engine
  rebuild through `ENGINE.md`.
- Until then `--release-test` ends early at its renderer-crash step, and the
  checks after it (other tabs keep running, the crashed tab loads again) do
  not run. Not verified: whether crashes that are not `chrome://crash` (out
  of memory, a killed renderer) take the same path.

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
- The memory benchmark (`scripts/memory-bench.sh`) runs through the
  self-test, which turns off Chrome's background throttling: it over-states
  memory and CPU compared with everyday use.
