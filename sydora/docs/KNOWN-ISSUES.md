# Known issues and limitations

Updated 2026-12-08. Each entry says what was observed and how to lift it.

## Security: the engine lags Chrome stable

- Sydora runs **Chrome 158.0.8127.91** (`sydora/engine.lock`). Chrome
  stable for Mac is **159.0.8154.59**; per the Chrome Releases blog
  (`scripts/chrome-cves.py 158.0.8127.88 159.0.8154.59`) 159 fixes
  **229 CVEs: 21 Critical, 182 High**, 21 Medium, 5 Low.
- Lifted by building Sydora's own 159 engine: a major version with
  Critical fixes, so 48 hours (24 if one is exploited) under the
  [Chromium update protocol](ENGINE.md). `sydora-security-watch.yml` keeps
  the "Engine security skew" issue open until it is pinned.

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
  Swift optimiser on this code, not SwiftPM's release settings.
- Evidence, 2026-12-08 (M3 Pro, Swift 6.2.3, engine 158.0.8127.91):
  - `-Xswiftc -O`, full self-test: 116 checks pass, then `EXC_BREAKPOINT`
    inside Chromium's allocator (PartitionAlloc, reached through
    `ChromeMain`'s malloc shim). The Swift side of the stack is
    `swift_slowAllocTyped` ← `_StringGuts.append` ←
    `CommandBarModel.rebuild()` ← `query.didSet`. The allocator detects a
    corrupted heap when the string grows: the corruption happened earlier
    (an over-release, a double free or a race), so the trapping line is a
    witness, not the cause. It is not a codegen trap in that function.
  - `--sanitize=address`: the app spins at ~100% CPU with no output for
    7 minutes and was stopped. ASan and Chromium's malloc shim
    (PartitionAlloc) do not work in one process, so ASan cannot be used
    with the prebuilt engine.
  - Ruled out by reading: the SQLite bindings (all text and blobs bound
    with `SQLITE_TRANSIENT`), `#if DEBUG`-only code paths, the
    `@convention(c)` cast of the one IMP the app calls.
  - Not discriminating, so not run: `-enforce-exclusivity=checked`
    (already the default under `-O`).
- Next steps, each needs an engine build: an engine without the
  PartitionAlloc malloc shim (`use_partition_alloc_as_malloc=false`) so
  ASan or `MallocScribble`/Guard Malloc can see the first bad write; or
  bisect by file with `@_optimize(none)` starting with the command bar,
  the history store and the Objective-C bridges that hand objects across
  the engine boundary (`Unmanaged`, `takeRetainedValue`).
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

## A renderer crash ends the whole app

- Reproduced with engine 158.0.8127.91 (`engine.lock`), on unmodified
  `main` and with `--release-test`: after `chrome://crash` in one tab,
  Chromium logs `sad_tab_controller.cc:32 Check failed: browser_view.` and
  the app ends with a segmentation fault. One page's renderer crash should
  only show that tab's crash page; every other tab and window keeps running.
- Likely cause: the sad tab looks for the tab's `BrowserView`
  (`FindContentsWebView`), a check that is not fatal before M162 and is then
  dereferenced. Sydora's panes live in hidden browsers with no
  `BrowserView`. Fixing it is an engine change (`engine/chromium/openarch/`,
  e.g. not creating Chrome's sad tab for Sydora's panes, which already
  report the crash through `renderProcessGoneHandler`), so it needs an engine
  rebuild through `ENGINE.md`.
- Until then `--release-test` ends early at its renderer-crash step, and the
  checks after it (other tabs keep running, the crashed tab loads again) do
  not run. Not verified: whether crashes that are not `chrome://crash` (out
  of memory, a killed renderer) take the same path.

## Self-test

- `--selftest` has checks that need an idle Mac (focus and keyboard: Peek,
  Boost, ⌘W, collapsed-sidebar float, …); they fail on a busy Mac and on
  unmodified upstream too. `--import-test` must pass with 0 failures: CI
  and `release.sh` gate on it.
- The memory benchmark (`scripts/memory-bench.sh`) runs through the
  self-test, which turns off Chrome's background throttling: it over-states
  memory and CPU compared with everyday use.
