# Known issues and limitations

Updated 2026-12-08. Each entry says what was observed and how to lift it.

## Security: the engine lags Chrome stable

- Sydora runs OpenArch's engine **Chrome 158.0.8127.88**
  (`sydora/engine.lock`). Chrome stable for Mac is **159.0.8154.59**; per
  the Chrome Releases blog (`scripts/chrome-cves.py 158.0.8127.88
  159.0.8154.59`) 159 fixes **229 CVEs: 21 Critical, 182 High**, 21 Medium,
  5 Low. OpenArch has no 159 engine yet.
- Same exposure as OpenArch itself. `sydora-watch.yml` opens an issue daily
  until it is closed; when OpenArch publishes a 159 engine, re-pin
  (`sydora/README.md`, "New engine"). Building it yourself needs ~80 GB
  free: [ENGINE.md](ENGINE.md).

## Swift 6.2.3 (Xcode 26.2) and the release configuration

- Symptom: crash `UnsafeMutablePointer.initialize overlapping range` in
  `CommandBarModel.rebuild()` (`CommandBar.swift`, string interpolation
  `"open:\(url)"`) during the inline-completion self-test; with `-Osize` no
  crash but wrong (empty) completions. Also with `-Onone` under the release
  configuration and without whole-module optimisation; the debug
  configuration passes deterministically. Not reproducible standalone.
  That it fails at `-Onone` in release suggests memory corruption that the
  release layout exposes, not only an optimiser bug: worth a run with
  `-sanitize=address`.
- Workaround: `sydora/brand.env` builds the Swift layer in the **debug**
  configuration when the toolchain is Swift 6.2.x (the build prints it).
  The Chromium engine is unaffected (prebuilt, optimised). Cost: an
  unoptimised Swift UI layer — slower sidebar and command-bar code, larger
  binary. `SYDORA_SWIFT_FLAGS` (passed to `swift build`) allows trying
  flags.
- Tried 2026-12-08: the debug configuration with `-Xswiftc -O` crashes the
  same way (trap right after the inline-completion step). So it is the
  Swift optimiser on this code, not SwiftPM's release settings. Next
  steps: `-sanitize=address` in debug to look for real memory corruption,
  then bisect by file with `@_optimize(none)`.
- Fix: a newer Xcode, then delete the block in `brand.env` and run
  `release.sh --dry-run`.

## Identity leftovers that need an engine rebuild

- Chromium's helper apps are still named "Chromium Helper" with bundle ids
  `org.chromium.Chromium.helper*`, shared with OpenArch (Activity Monitor,
  some macOS prompts). Data and keychain are separate regardless.
- The dock-tile plug-in bundle is still `OpenArchDockTile.docktileplugin`
  (class renamed to `SydoraDockTile`, own notification and folder).

## Signing and distribution

- Public builds are ad hoc: they run on the Mac that built them. Another
  Mac needs a Developer ID signature and notarization (`SIGN_IDENTITY`,
  `TEAM_ID` in your `identity.local.env`). An Apple Development certificate
  expires yearly: rebuild before it does.
- The keychain item "<NAME> Safe Storage" is bound to the signing identity;
  a build signed differently asks for keychain access again, or (ad hoc)
  uses Chromium's mock key, so its cookies would not be readable.

## Kept external services

- `share.openarch.app`: OpenArch's link-sharing relay, contacted only when
  you share a link from the app. Not self-hosted yet (`relay/` has the
  server).
- Chromium's component updater (Safe Browsing, CRLSets, Widevine) talks to
  Google, as in Chrome.
- Turned off: remote feature switches (`openarch.app/feature-switches.json`)
  and OpenArch's in-app updater. No telemetry exists.

## Migration from Arc

- Easels and Notes are stored on Arc's servers; they cannot be imported
  from the Mac. Export them from Arc while it still works.
- Arc's "URL contains …" link rules are not mapped (only the default).
- Favicons of non-default profiles are not imported; they load again on visit.
- Arc profiles from another Mac (no space here) are skipped on purpose.
- A backup taken while Arc runs may show a SQLite freelist warning for
  `Web Data`; a cold backup with Arc quit avoids it.

## Self-test

- `--selftest` has checks that need an idle Mac (focus and keyboard: Peek,
  Boost, ⌘W, collapsed-sidebar float, …); they fail on a busy Mac and on
  unmodified upstream too. `--import-test` must pass with 0 failures: CI
  and `release.sh` gate on it.
- The memory benchmark (`scripts/memory-bench.sh`) runs through the
  self-test, which turns off Chrome's background throttling: it over-states
  memory and CPU compared with everyday use.
